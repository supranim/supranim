#
# Supranim is a high-performance web framework for building
# web applications and microservices in Nim
# 
#   (c) 2026 LGPL-v3-or-later License | Made by Humans from OpenPeeps
#   https://supranim.com | https://github.com/supranim
#
import std/[macros, os, net, tables, strutils, hashes, macrocache, posix]

import pkg/threading/[once, rwlock, channels]

import pkg/kapsis
import pkg/kapsis/interactive/prompts
import pkg/openparser/[json, yaml, toml]

import ../network/webserver
import ./[config, paths, request, response, router]
import pkg/powpow/proto/httpserver
export httpserver.HttpServerOptions

import ../support/uuid

export json, yaml, toml, paths, macros
export registerCallback, unregisterCallback
# Re-export the configuration API (`Configuration` variant, loaders,
# `config()`/`staticConfig()` support). `config` itself is the runtime
# accessor proc below, so the module is exported member-wise.
export Configuration, ConfigurationFormat, ConfigValue, ConfigError,
  ConfigEntry, configFileExtensions, formatForExt,
  parseConfiguration, loadConfigurations, scanConfigDir, stripStatic,
  get, isNil, getStr, getInt, getFloat, getBool,
  putStr, putInt, putFloat, putBool,
  staticConfig, staticConfigFromDir

# NOTE: `threading/channels` is intentionally NOT re-exported here.
# It provides generic `send`/`recv` overloads that would leak into every
# importer and break overload resolution in macro-generated code.
# `ServiceChan`/`ServiceMsg` reach service code via
# `supranim/core/services`, which imports `threading/channels` directly.

type
  JsonString* = string  # an alias for JSON string

  ApplicationAssetsHandler* = proc (req: var Request, res: var Response, foundRes: var bool) {.closure.}
  ApplicationThreadCallback* = proc (app: ptr ApplicationObject) {.closure.}

  ServiceMsg* = object
    ## Envelope exchanged between the main application and
    ## channel-based (`ThreadService`) services.
    ## The `Application` owns one `ServiceChan` per service, created at
    ## `start*Service` time and shared with the worker thread: jobs
    ## travel main-app -> worker on the `jobs` pair, replies travel
    ## worker -> main-app on the `replies` pair (kept separate so the
    ## main app can never dequeue its own job while waiting for a
    ## reply). Workers exit on the `ServiceStopAction` poison pill
    ## sent by the generated `stop*Service` proc (both pairs stay
    ## registered for the service's lifetime, so neither queue closes
    ## underneath it).
    id*: int64
    action*: string
    payload*: string

  ServiceChan* = object
    ## Channel pairs of a `ThreadService` (see
    ## `pkg/threading/channels`): send on a pair's `sender` half,
    ## receive on its `receiver` half.
    jobs*: ChannelPair[ServiceMsg]
      ## Main application -> worker thread (`sender` sends jobs,
      ## `receiver` receives them in the worker).
    replies*: ChannelPair[ServiceMsg]
      ## Worker thread -> main application (`sender` sends replies
      ## in the worker, `receiver` receives them in the main app).

  ApplicationObject = object
    key*: Uuid
      ## The unique application instance key
    port: Port
      ## The port number the application listens on
    address*: string
      ## The address the application binds to
    configs*: OrderedTableRef[string, Configuration]
      ## A table of configuration documents, one per config file
      ## (`.yml`/`.yaml`, `.toml`, `.json`), stored natively.
      ## Top-level `static` blocks are stripped at load time;
      ## read compile-time settings via `staticConfig[T]()` instead.
    applicationPaths* : ApplicationPaths
      ## The application paths object that manages directory paths for the application
    assetsHandler*: ApplicationAssetsHandler
      ## Custom handler for serving static assets. If not defined,
      ## static assets will be served from the `assets/` directory in
      ## the application root. In development this is convenient, but
    server*: WebServer
      ## The web server instance that handles incoming HTTP requests.
      ## This is initialized when the application starts.
    router*: HttpRouterInstance
      ## The HTTP router instance that manages route registration and request handling.
      ## This is initialized during application setup.
    threadChans*: TableRef[string, ServiceChan]
      ## Application-owned channel pairs for `ThreadService`
      ## job-threads, keyed by service name. Created by the generated
      ## `start*Service` proc, looked up by the generated `api` handles
      ## and by `sendServiceMsg` / `recvServiceMsg` below.

  AppConfigDefect* = object of CatchableError

proc info*(str: string, indentSize = 0) =
  echo indent(str, indentSize)

#
# ApplicationObject Instance
#
var
  App*: ptr ApplicationObject
  onceApp = createOnce()

type
  Application* = ptr ApplicationObject
    ## Alias for the application object pointer

proc initApplication* =
  ## Initialize the application and returns the singleton instance
  once(onceApp):
    App = createShared(ApplicationObject)
    App[].applicationPaths = ApplicationPaths()
    App[].threadChans = newTable[string, ServiceChan]()

proc appInstance*: Application =
  ## Returns the singleton application instance
  # TODO rename to `app()`
  initApplication()
  result = App

proc AppInstance*: Application =
  ## Returns the singleton application instance
  initApplication()
  result = App

proc getApplication*: Application =
  ## Returns the singleton application instance
  initApplication()
  result = App

proc app*: Application =
  ## An alias for `getApplication`, returning a singleton app instance
  getApplication()

proc paths*(app: Application): ApplicationPaths =
  ## Returns the application paths
  result = app.applicationPaths

#
# Config API
#
proc config*(app: Application, key: string): ConfigValue =
  ## Runtime configuration lookup. `key` has the shape `file.key.path`;
  ## the value is read from the natively-parsed document and wrapped in
  ## a `ConfigValue` — use `getStr`/`getInt`/`getFloat`/`getBool` on it.
  ## Unknown files and missing keys return a nil node (check with `isNil`).
  let dotIdx = key.find('.')
  if dotIdx <= 0 or dotIdx == key.len - 1:
    return ConfigValue(format: cfgYaml, yamlNode: nil)
  let id = key[0 ..< dotIdx]
  let rest = key[dotIdx + 1 .. ^1]
  if not system.isNil(app.configs) and app.configs.hasKey(id):
    return app.configs[id].get(rest)
  return ConfigValue(format: cfgYaml, yamlNode: nil)

proc loadServerOptions*(app: Application, prefix = "app.server"): HttpServerOptions =
  ## Builds powpow `HttpServerOptions` from `<prefix>.*` runtime config
  ## (`max_body_size`, `read_timeout_ms`, ...). Missing keys keep the
  ## powpow defaults from `defaultHttpServerOptions()`.
  result = defaultHttpServerOptions()
  template opt(key: string, dst: untyped) =
    block:
      let v = app.config(prefix & "." & key)
      if not v.isNil:
        dst = typeof(dst)(v.getInt)
  opt("max_body_size", result.maxBodySize)
  opt("max_stream_body_size", result.maxStreamBodySize)
  opt("max_file_size", result.maxFileSize)
  opt("max_field_size", result.maxFieldSize)
  opt("max_connections", result.maxConnections)
  opt("max_pipeline_depth", result.maxPipelineDepth)
  opt("read_timeout_ms", result.readTimeoutMs)
  opt("ws_idle_timeout_ms", result.wsIdleTimeoutMs)
  opt("timeout_sweep_ms", result.timeoutSweepMs)
  opt("keep_alive_timeout_ms", result.keepAliveMs)

when defined supranimEmbedConfig:
  proc embedConfigs: NimNode {.compileTime.} =
    ## Reads the application's `config/` directory at compile time and
    ## generates code that initializes `App.configs` from the embedded
    ## `.yml`/`.yaml`, `.toml` and `.json` files.
    result = newStmtList()
    add result, quote do:
      App.configs = newOrderedTable[string, Configuration]()
    for entry in scanConfigDir(configPath):
      let
        key = newLit(entry.name)
        ext = newLit(entry.ext)
        content = newLit(readFile(entry.path))
        cfg = newLit(entry.path)
      add result, quote do:
        try:
          App.configs[`key`] = parseConfiguration(`ext`, `content`)
          App.configs[`key`].stripStatic()
        except ConfigError as e:
          displayError(e.msg & "\n" & `cfg`, quitProcess = true)

macro seedEmbeddedEnvSample*(destFile: string): untyped =
  ## Emits a `writeFile` seeding `destFile` with the project's
  ## `.env.sample` baked into the binary at compile time.
  ## Emits nothing when the project has no `.env.sample`, and never
  ## touches an existing file. This is what lets a binary built on
  ## another machine (e.g. a GH Action runner without the project
  ## sources) bootstrap a fresh runtime directory on first `start`.
  result = newStmtList()
  let samplePath = rootPath / ".env.sample"
  if fileExists(samplePath):
    let content = newLit(readFile(samplePath))
    result = quote do:
      if not fileExists(`destFile`):
        writeFile(`destFile`, `content`)

macro seedEmbeddedConfigs*(runtimePath: string): untyped =
  ## Emits one guarded `writeFile` per project config file, seeding
  ## `<runtimePath>/config/<name><ext>` from the contents baked into
  ## the binary at compile time. Existing files are never touched.
  ## Duplicate base names are left for the runtime loader to report,
  ## exactly as it does today.
  result = newStmtList()
  var entries: seq[ConfigEntry] = @[]
  try:
    entries = scanConfigDir(configPath)
  except ConfigError:
    return
  for entry in entries:
    let
      fname = newLit(entry.name & entry.ext)
      content = newLit(readFile(entry.path))
    result.add quote do:
      block:
        let dest = `runtimePath` / "config" / `fname`
        if not fileExists(dest):
          writeFile(dest, `content`)

#
# ApplicationObject API
#
template initHttpRouter* =
  App.key = newUuidV4()
  macro initHttpRouterMacro() =
    result = newStmtList()
    var registerRoutes = newStmtList()
    for k, ctrl in queuedRoutes:
      add registerRoutes, ctrl
    add result, quote do:
      assert App != nil, "Application instance is not initialized"
    add result,
      newProc(
        ident"loadRoutes",
        body = nnkStmtList.newTree(
          nnkPragmaBlock.newTree(
            nnkPragma.newTree(ident"gcsafe"),
            nnkStmtList.newTree(
              newAssignment(
                newDotExpr(ident"App", ident"router"),
                newCall(ident"newHttpRouter")
              ),
              registerRoutes
            )
          )
        ),
      )
    add result, newCall(ident"loadRoutes")
    add result, quote do:
      App.router.errorHandler(Http404, get4xx)
  initHttpRouterMacro()

when defined supraMicroservice:
  # Supranim's microservice architecture
  # builds pluggable modules as Shared Libraries.
  proc loadPluggableModules*(app: ApplicationObject) =
    ## Autoload pluggable modules from dynamic libraries
    displayInfo("Autoload Pluggable Modules")
    for path in walkDirRec(binPath / "modules" / "controller"):
      if path.endsWith(".dylib"):
        var lib: LibHandle = dynlib.loadLib(path)
        if not lib.isNil:
          let callableHandle = cast[PluggableController](lib.symAddr("getTestpage"))
          if not callableHandle.isNil:
            app.modules.controller[hash("getTestpage")] = callableHandle
          else: discard
  
  proc enablePluginManager(app: ApplicationObject) =
    displayInfo("Enable Plugin Manager")
    app.pluginmanager = initPluginManager()
    for path in walkDirRec(binPath / "modules" / "controller"):
      let module: ptr AutoloadPluggableModule =
        app.pluginmanager.autoloadModule(path, rootPath)
      if not module.isNil:
        for route in module[].routes[].routes:
          app.router.registerRoute((route[1], route[2]), route[3], module[].controllers[route[0]])
  
  # proc controllers*(app: ApplicationObject, key: string): PluggableController =
  #   ## Retrieves a Pluggable Controller by `key`. If not found
  #   ## returns `nil`
  #   let key = hash(key)
  #   if likely(app.modules.controller.hasKey(key)):
  #     result = app.modules.controller[key]

  # proc exec*(ctrl: PluggableController, req: ptr Request, res: ptr Response) =
  #   ## Executes a Pluggable Controller
  #   if likely(not ctrl.isNil):
  #     ctrl(req, res)
  #   else:
  #     res[].code = HttpCode(500)

  # proc getModel*(app: ApplicationObject, k: string): PluggableModel =
  #   ## Retrieve a Pluggable Model
  #   let k = hash(k)
  #   if likely(app.modules.model.hasKey(k)):
  #     result = app.modules.model[k]

else:
  #
  # Supranim's monolithic architecture.
  #
  # Bundle Middleware, Controller and Route modules
  # as part of the main application
  #
  proc loadEventListeners*: NimNode {.compileTime.} =
    # walks recursively and auto discover event listeners
    result = newStmtList()
    # add result, newCall(ident"initEventManager")
    for f in walkDirRec(eventsPath / "listeners"):
      if f.endsWith(".nim"):
        if f.splitFile.name[0] notin ['!', '_']:
          add result, nnkImportStmt.newTree(newLit(f))

  proc loadEventQueues*: NimNode {.compileTime.} =
    # walks recursively and auto discover queue jobs
    # available at `src/service/event/queue/*.nim`.
    # nim files prefixed with `!` or `_` will be ignored
    result = newStmtList()
    if dirExists(eventsPath / "queue"):
      for f in walkDirRec(eventsPath / "queue"):
        if f.endsWith(".nim"):
          if f.splitFile.name[0] notin ['!', '_']:
            add result, nnkImportStmt.newTree(newLit(f))
  
  proc loadMiddlewares: NimNode {.compileTime.} =
    # walks recursively and auto discover middleware handles
    # available at /middleware/*.nim.
    result = newStmtList()
    for fMiddleware in walkDirRec(middlewarePath):
      if fMiddleware.endsWith(".nim"):
        let f = fMiddleware.splitFile
        if f.name[0] notin ['!', '_']:
          add result, nnkImportStmt.newTree(newLit(fMiddleware))
          let x = newLit(f.name)

  proc loadControllers: NimNode {.compileTime.} =
    # walks recursively and auto discover controllers
    # available at /controller/*.nim
    # nim files prefixed with `!` will be ignored
    result = newStmtList()
    for fController in walkDirRec(basePath / "controller"):
      if fController.endsWith(".nim"):
        let f = fController.splitFile
        if f.name[0] notin ['!', '_']:
          add result, nnkImportStmt.newTree(newLit(fController))

macro init*(appInstance; skipLocalConfig: static bool = false, initBody: untyped = nil) =
  ## Initializes Supranim application instance. This macro is responsible for
  ## setting up the application, loading configurations, initializing services, and preparing the app to handle incoming requests.
  ## The `initBody` parameter allows injection of custom initialization code during the application setup process.
  result = newStmtList()
  add result, quote do:
    import std/[httpcore, macros, macrocache, options]
    import pkg/supranim/core/[request, response]

    import pkg/kapsis/[framework, runtime, types]
    import pkg/kapsis/interactive/prompts

  add result, newCall(ident"initApplication")
  let skipLit = ident(if skipLocalConfig: "true" else: "false")
  add result, quote do:
    # Remember the local-config mode for `initStartCommand`: apps that
    # seed `App.configs` in memory (`skipLocalConfig = true`) must not
    # have it replaced from the runtime config directory later.
    appSkipLocalConfig = `skipLit`
  if not skipLocalConfig:
    # Some Supranim-based apps may want to skip the loading of local configuration files
    # when the structure of the application is different from the default one.
    # In such cases, the `skipLocalConfig` parameter can be set to `true` to
    # skip the loading of local config files.
    when not compileOption("app", "lib"):
      # Application Initialization via Kapsis CLI
      when defined supranimEmbedConfig:
        # config files are embedded into the binary at compile time
        add result, embedConfigs()
      else:
        add result, quote do:
          try:
            App.configs = loadConfigurations(App.applicationPaths.resolve("config"))
          except ConfigError as e:
            displayError(e.msg, quitProcess = true)
  
  if initBody != nil:
    add result, quote do:
      `initBody`

  #
  # Autoload Service Providers
  #
  var serviceProviders = newNimNode(nnkStmtList)
  for path in walkDirRec(servicePath / "provider"):
    let f = path.splitFile
    if f.ext == ".nim" and f.name[0] notin ['_', '!']:
      serviceProviders.add(nnkImportStmt.newTree(newLit(path)))

  when defined supraMicroservice:
    add result, quote do:
      app.router.errorHandler(Http404, DefaultHttpError)
      app.router.errorHandler(Http500, DefaultHttpError)
      app.enablePluginManager()
  else:
    add result, loadEventListeners()
    add result, loadEventQueues()
    add result, loadMiddlewares()
    
    # include `routes.nim` module
    add result, nnkIncludeStmt.newTree(
      newLit(basePath / "routes.nim"))

    add result, loadControllers()

    # inject the base middlewares and route handlers before 
    # adding the service providers, so that they are available to all services.
    add result, quote do:
      initHttpRouter()

    # add the service providers
    add result, serviceProviders

const SafeThreadVarSeq* = CacheSeq"WithThreadCallbackStmt"
  ## A macro cache sequence that stores thread-safe initializations that need to be executed
  ## in the context of the application thread. This is used to ensure that certain operations that require
  ## access to the application instance or its resources are performed in a thread-safe manner.

macro withThreadCallback*(appInstance, callback: untyped) =
  ## Registers a callback to be executed in the context of
  ## the application thread. This is useful for performing thread-safe
  ## operations that require access to the application instance or its resources.
  SafeThreadVarSeq.add(callback)

macro injectSafeThreadCallbacks*() =
  ## Expands the registered thread callbacks into actual procedure calls
  ## that will be executed in the application thread context.
  var stmt = newStmtList()

  # injects supranim threadvar router and error handlers
  # stmt.add quote do:
  #   initRouter()
  #   Router.errorHandler(Http404, get4xx)

  for callback in SafeThreadVarSeq:
    stmt.add(callback)
  
  result = newProc(
    name = ident("startupCallback"),
    pragmas = nnkPragma.newTree(ident"thread"),
    body = nnkPragmaBlock.newTree(
      # marks the procedure as GC-safe to allow it to be called from a GC-safe context
      nnkPragma.newTree(ident"gcsafe"),
      stmt
    )
  )

var appInitialized* = false
  # This flag is used to track whether the application has been initialized via CLI.
  # If the application is not initialized, it will not start
  # the server and will exit instead to prevent unintended execution.

var appSkipLocalConfig* = false
  # Whether the application skips the default local configuration files
  # (set by `App.init(skipLocalConfig = true)`). `initStartCommand` honors
  # it by leaving the runtime config directory alone, so in-memory seeds
  # are never replaced from files.

template initStartCommand*(v: Values, createDirs = true) =
  ## Kapsis `init` command handler
  displayInfo("Initializing application...")
  let path = $(v.get("project").getPath)
  if App.applicationPaths.init(path, createDirs):
    # try to initialize the application
    let runtimePath = App.applicationPaths.getInstallationPath()
    displayInfo(span("Runtime path:"), cyanSpan(runtimePath))
    # Seed the runtime `.env` on first run (existing files are never
    # touched), then load it into the process environment. The project's
    # own `.env` wins when the sources are present (local dev); otherwise
    # the `.env.sample` baked into the binary seeds a fresh runtime, so a
    # binary built on another machine (e.g. a GH Action runner) bootstraps
    # without the project sources.
    let runtimeEnv = runtimePath / ".env"
    if not fileExists(runtimeEnv):
      if fileExists(rootPath / ".env"):
        copyFile(rootPath / ".env", runtimeEnv)
      else:
        seedEmbeddedEnvSample(runtimeEnv)
        if not fileExists(runtimeEnv) and fileExists(rootPath / ".env.sample"):
          copyFile(rootPath / ".env.sample", runtimeEnv)
    try:
      loadEnv(runtimePath)
    except SupranimEnvLoader as e:
      displayError(e.msg, quitProcess = true)
    when not defined supranimEmbedConfig:
      if not appSkipLocalConfig:
        # Seed the runtime config directory from the project sources when
        # present (local dev), backfilled from the configs baked into the
        # binary (covers binaries built elsewhere, e.g. a GH Action
        # runner). Existing files are never touched; new defaults (e.g.
        # configs added by recipes after the first run) are backfilled
        # automatically. Skipped for in-memory-config apps
        # (`skipLocalConfig = true`), which keep reading from memory.
        createDir(runtimePath / "config")
        if dirExists(configPath):
          for file in walkFiles(configPath / "*"):
            let f = file.splitFile
            if f.ext.toLowerAscii in configFileExtensions:
              let dest = runtimePath / "config" / f.name & f.ext
              if not fileExists(dest): copyFile(file, dest)
        seedEmbeddedConfigs(runtimePath)
        # `App.init` loaded configs before the installation path was
        # known; refresh from the now-seeded runtime directory so the
        # service providers below see the real configuration.
        try:
          App.configs = loadConfigurations(runtimePath / "config")
        except ConfigError as e:
          displayError(e.msg, quitProcess = true)
    appInitialized = true

template cli*(app: Application, cliCommands) {.dirty.} =
  ## Injects CLI commands into the application using Kapsis command framework
  macro registerCommands(cliCmds) =
    result = newStmtList()
    when not compileOption("app", "lib"):
      # register CLI commands only if the application is not built as a library
      var cliCommandsStmt = nnkStmtList.newTree(
        nnkCall.newTree(
          newIdentNode("initKapsis"),
          nnkStmtList.newTree(
            nnkCall.newTree(newIdentNode("commands"), cliCmds)
          )
        )
      )
      add result, quote do:
        `cliCommandsStmt` # inject the CLI commands into the application
        if not appInitialized: quit() # prevent the application from running if it has not been initialized via CLI
  registerCommands(cliCommands)

template services*(app: Application, servicesStmt) {.inject.} =
  macro preloadServices(node) =
    result = newStmtList()
    add result, nnkImportStmt.newTree(
      nnkInfix.newTree(
        ident"/",
        ident"supranim",
        nnkInfix.newTree(
          ident"/",
          ident"core",
          ident "services"
        )
      )
    )
    var blockStmt = newNimNode(nnkBlockStmt)
    add blockStmt, newEmptyNode()
    add blockStmt, node
    add result, blockStmt
    # add result, newCall(ident"extractThreadServicesBackend")
    # add result, newCall(ident"extractThreadServicesClient")
  preloadServices(servicesStmt)

macro initApp*(args: varargs[untyped]): untyped =
  ## Minimal DSL for the main application file. Wraps the standard
  ## initializer (`App.init`) and forwards each section to the matching
  ## template, so current behavior is unchanged — only the shape changes:
  ##
  ## .. code-block:: nim
  ##   initApp:
  ##     cli do:
  ##       start path(project):
  ##         initStartCommand(v, createDirs = false)
  ##     services do:
  ##       storage.init(App)
  ##     serveAssets "/static": # optional public URL prefix, default "/assets"
  ##       assets.embedAssets("assets")
  ##       assets.embedDirectory("storage/icons", "icons")
  ##       assets.preloadBundle("assets")
  ##       assets.preloadBundle("icons")
  ##     run do(app: Application):
  ##       app.server.registerCallback("/ws",
  ##         proc (req: HttpRequest, res: HttpResponse) {.gcsafe.} =
  ##           discard websocketUpgrade(res, req, onOpen = onOpenCallback,
  ##             onClose = onClose, onError = onError))
  ##
  ## The `(app: Application)` parameter on a `do` block is optional.
  ## `services` and `run` sections invoke a parameterized block with the
  ## application instance, so `app` inside the body is a real binding —
  ## a template parameter alone is NOT a lexical binding (a bare `app`
  ## would resolve to the caller's `app` package instead). `cli`
  ## sections always forward the bare command declarations.
  ##
  ## Apps that skip the default config loading (like StupidGreen) pass
  ## the flag through and provide the init body as a `config` section:
  ##
  ## .. code-block:: nim
  ##   initApp(skipLocalConfig = true):
  ##     config do:
  ##       App.configs["app"] = parseConfiguration(".toml", "...")
  ##     cli do:
  ##       ...
  ##
  ## `cli do:` / `services do:` / `run do:` sections are forwarded to the
  ## `App.cli` / `App.services` / `App.run` templates, in body order
  ## (so `run` goes last, after the services it needs). The `run` section
  ## is optional: when omitted, a default `App.run()` is appended
  ## automatically so the server starts with no custom startup block.
  ## The `serveAssets:` section holds the user's
  ## own embed statements, emitted verbatim
  ## (after an automatic `import pkg/supranim/service/assets`). The
  ## predefined handler is always installed: embedded bundle in
  ## release, disk fallback under the public path (default `/assets/`,
  ## overridable via `serveAssets "/static":`), then theme fallback
  ## when the app provides `resolvePublicAsset` (it receives the
  ## request path with the public prefix stripped). Omit the section
  ## for no handler. Anything after this macro stays as is.
  ##
  ## Any other statements (e.g. `startCommand`/`updateCommand` handler
  ## procs, which kapsis resolves by command-name convention and which
  ## need the imports `App.init` injects) are emitted verbatim, in order,
  ## between `App.init()` and the section expansions. Anything after this
  ## macro (`App.run`, etc.) stays as is.
  var
    skipLocalConfig = false
    skipGiven = false
    mainBody: NimNode = nil
  if args.len == 0:
    error("initApp expects a body block")
  for opt in args[0 .. ^2]:
    # `initApp:` alone passes just the body; anything before the final
    # node must be a `skipLocalConfig = <bool>` option.
    if args.len == 1:
      break
    if opt.kind != nnkExprEqExpr or opt[0].kind != nnkIdent or
        opt[0].strVal != "skipLocalConfig":
      error("initApp accepts only a `skipLocalConfig = true|false` option", opt)
    skipGiven = true
    if opt[1].kind in {nnkIdent, nnkSym}:
      skipLocalConfig = opt[1].strVal == "true"
    else:
      skipLocalConfig = repr(opt[1]).strip() == "true"
  mainBody = args[^1]
  if mainBody.kind == nnkDo:
    mainBody = mainBody[^1]
  if mainBody.kind != nnkStmtList:
    error("initApp expects a body block", args)
  result = newStmtList()
  var configBody: NimNode = nil
  for section in mainBody:
    if section.kind in {nnkCommand, nnkCall} and section.len == 2 and
        section[0].kind == nnkIdent and section[0].strVal == "config":
      if configBody != nil:
        error("initApp accepts only one `config do:` section", section)
      let last = section[^1]
      if last.kind == nnkDo:
        configBody = last[^1]
      elif last.kind in {nnkStmtList, nnkStmtListExpr}:
        configBody = last
      else:
        error("initApp: expected `config do:` with a body block", section)
  if configBody == nil and not skipGiven:
    add result, quote do:
      App.init()
  else:
    # NOTE: built manually so the node matches the parser-native shape
    # of `App.init(skipLocalConfig = true) do: ...`
    # (`nnkCall[dotExpr, exprEqExpr?, stmtList?]`).
    var initCall = nnkCall.newTree(
      nnkDotExpr.newTree(ident"App", ident"init"))
    if skipGiven:
      initCall.add nnkExprEqExpr.newTree(
        ident"skipLocalConfig", newLit(skipLocalConfig))
    if configBody != nil:
      initCall.add configBody
    add result, initCall
  var sections = newSeq[NimNode]()
  for s in mainBody:
    if s.kind in {nnkCommand, nnkCall} and s.len == 2 and
        s[0].kind == nnkIdent and s[0].strVal == "config":
      continue
    sections.add(s)
  let resolveSym = ident"resolvePublicAsset"
  var hasRunSection = false
  for section in sections:
    if section.kind in {nnkCommand, nnkCall} and section.len >= 2:
      var secName = ""
      let head = section[0]
      if head.kind == nnkIdent:
        secName = head.strVal
      elif head.kind == nnkDotExpr and head[^1].kind == nnkIdent:
        secName = head[^1].strVal
      if secName in ["cli", "services", "run"]:
        if secName == "run":
          hasRunSection = true
        let last = section[^1]
        if last.kind == nnkDo and secName != "cli":
          # A parameterized `do(app: Application):` is forwarded INTACT
          # and *invoked* with the application instance. The receiver
          # templates splice their block as a bare statement, where a
          # standalone proc literal would be discarded (compile error) —
          # so `newCall(dotExpr, doNode)` alone is not enough. Capital
          # `App` is the only correct argument: lowercase `app` at the
          # emission scope would resolve to the caller's `app` package.
          add result, newCall(
            nnkDotExpr.newTree(ident"App", ident(secName)),
            newCall(last, ident"App")
          )
        elif last.kind in {nnkStmtList, nnkStmtListExpr} or
            (last.kind == nnkDo and secName == "cli"):
          # Bare bodies — and `cli` declarations, which kapsis needs raw
          # — are forwarded unwrapped, preserving the parser-native
          # `nnkCall[dotExpr, stmtList]` shape (built manually, not via
          # `quote do:`).
          let inner = if last.kind == nnkDo: last[^1] else: last
          add result, newCall(
            nnkDotExpr.newTree(ident"App", ident(secName)),
            inner
          )
        else:
          error("initApp: expected `cli do:` / `services do:` / `run do:` with a body block", section)
        continue
      var guardLit = newLit("/assets/")
      if secName == "serveAssets":
        # `serveAssets:` section: the body holds the user's own embed
        # statements (`assets.embedAssets(...)`,
        # `assets.embedDirectory(...)`, `assets.preloadBundle(...)`),
        # emitted verbatim (after an automatic
        # `import pkg/supranim/service/assets`). The predefined handler
        # is always installed: embedded bundle in release, disk fallback
        # under the public path, then theme fallback when the app provides
        # `resolvePublicAsset` (it receives the request path with the
        # public prefix stripped). An optional path (`serveAssets "/static":`)
        # changes the served URL prefix. A lone `serveAssets: true`
        # installs just the handler (bundling done elsewhere).
        let last = section[^1]
        var serveBody: NimNode
        if last.kind == nnkDo:
          serveBody = last[^1]
        elif last.kind in {nnkStmtList, nnkStmtListExpr}:
          serveBody = last
        else:
          error("initApp: expected `serveAssets:` with a body block", section)
        var pubPath = "/assets"
        if section.len > 2:
          if section.len == 3 and section[1].kind == nnkStrLit:
            pubPath = section[1].strVal
          else:
            error("initApp `serveAssets:` accepts one optional public path, e.g. `serveAssets \"/static\":`", section)
        if not pubPath.startsWith("/"):
          pubPath = "/" & pubPath
        while pubPath.len > 1 and pubPath.endsWith("/"):
          pubPath = pubPath[0 .. ^2]
        let guard = if pubPath == "/": "/" else: pubPath & "/"
        if serveBody.kind == nnkStmtList and serveBody.len == 1 and
            repr(serveBody[0]).strip() == "true":
          serveBody = newStmtList()
        guardLit.strVal = guard
        add result, quote do:
          import pkg/supranim/service/assets
          `serveBody`
      add result, quote do:
        App.withAssetsHandler:
          proc (req: var Request, res: var Response, foundRes: var bool) =
            when defined release:
              req.sendEmbeddedAsset(req.path, res.getHeaders(), foundRes)
            if not foundRes and req.path.startsWith(`guardLit`):
              req.sendAssets(req.path, res.getHeaders(), foundRes)
              if not foundRes:
                when compiles(`resolveSym`(req.path[`guardLit`.len .. ^1])):
                  let themeAsset = `resolveSym`(req.path[`guardLit`.len .. ^1])
                  if themeAsset.len > 0:
                    req.sendAssetFile(themeAsset, res.getHeaders())
                    foundRes = true
      continue
    # Anything else (command handler procs, comments, pragmas) passes
    # through verbatim in order: after `App.init()`'s imports, before the
    # `App.cli` registration below when placed before the `cli` section.
    add result, section

  if not hasRunSection:
    # No `run do:` section: start the server with the default (empty)
    # startup block, exactly like a trailing `App.run()`.
    add result, newCall(nnkDotExpr.newTree(ident"App", ident"run"))

template withAssetsHandler*(app: Application, handler: ApplicationAssetsHandler) =
  ## Inject a custom assets handler into the application. This allows you to define
  ## custom logic for serving static assets (CSS, JS, images, etc.) instead of using the
  ## default static file serving from the `assets/` directory
  app[].assetsHandler = handler

proc getPort*(app: Application): lent Port =
  ## Get port number
  result = app.port

proc getUuid*(app: Application): lent Uuid =
  ## Get ApplicationObject UUID
  result = app.key

proc getAddress*(app: Application): lent string =
  result = app.address

const ServiceStopAction* = "__stop__"
  ## Poison-pill `action` telling a `ThreadService` worker to exit its
  ## message loop. Sent by the generated `stop*Service` proc on the
  ## jobs pair's `sender` half (the application keeps both pairs
  ## registered for the service's lifetime, so neither queue closes
  ## early).

proc registerServiceChan*(app: Application, name: string, ch: ServiceChan) =
  ## Store the application-owned channel pair for the `ThreadService`
  ## called `name`. Called by the generated `start*Service` proc.
  app.threadChans[name] = ch

proc hasServiceChan*(app: Application, name: string): bool =
  ## Whether a channel pair is registered for the `ThreadService` called `name`.
  result = app.threadChans.hasKey(name)

proc getServiceChan*(app: Application, name: string): ServiceChan =
  ## Return the application-owned channel pairs for the
  ## `ThreadService` called `name` (a copy; the refcounted halves
  ## still share the same underlying queues).
  ## Raises `KeyError` when the service was not started.
  result = app.threadChans[name]

proc sendServiceMsg*(app: Application, name, action: string,
    payload: string = "", id: int64 = 0): bool {.discardable.} =
  ## Non-blocking send of a `ServiceMsg` to the `ThreadService` called `name`.
  ## Returns `false` when no channel is registered or the queue is full.
  if likely(app.threadChans.hasKey(name)):
    return app.threadChans[name].jobs.sender.trySend(
      ServiceMsg(id: id, action: action, payload: payload))
  false

proc recvServiceMsg*(app: Application, name: string): ServiceMsg =
  ## Blocking receive of a `ServiceMsg` from the `ThreadService` called `name`.
  ## Used for worker replies sent back on the replies channel.
  result = app.threadChans[name].replies.receiver.recv()

proc tryRecvServiceMsg*(app: Application, name: string, dst: var ServiceMsg): bool =
  ## Non-blocking receive of a `ServiceMsg` from the `ThreadService` called `name`.
  if likely(app.threadChans.hasKey(name)):
    return app.threadChans[name].replies.receiver.tryRecv(dst)
  false

template isServiceStop*(msg: ServiceMsg): bool =
  ## Whether `msg` is the worker shutdown poison pill.
  msg.action == ServiceStopAction

