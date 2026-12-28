import prologue
import std/asyncdispatch
import std/net
import json
import osproc
import os
import strutils
import times
import tables
import db_connector/db_sqlite
import std/[locks, sequtils, sysrand, base64, atomics]
import nimcrypto/[hash, hmac, sha2]

const
  AllowedLanguages = [
    "python", "javascript", "ruby", "php", "lua", "perl",
    "c", "cpp", "rust", "go", "java", "nim",
    "python-ds", "cpp-drogon"
  ]
  MaxCodeBytes = 65536
  MaxOutputBytes = 65536
  MaxBrokerMessage = (MaxCodeBytes + 1024) * 6
  MaxConcurrentExecutions = 2
  RunRequestsPerMinute = 20
  SnippetRequestsPerMinute = 20
  SnippetReadRequestsPerMinute = 60
  HealthRequestsPerMinute = 30
  SnippetTtlDays = 30
  # Total snippet storage and what one snippet costs besides its code. One client
  # holds at most 1/16 of the capacity, or 1/256 once three quarters are used.
  DefaultSnippetCapacity = 256 * 1024 * 1024
  SnippetOverhead = 4096
  SnippetPurgeIntervalSeconds = 3600
  RuntimeCheckCacheSeconds = 10.0
  DataRoot = "data"
  DbPath = DataRoot / "snippets.db"
  ClientKeyPath = DataRoot / "client.key"
  SandboxRoot = "sandbox"

type
  SandboxSpec = object
    fileName: string
    image: string
    command: string
    timeoutSeconds: int
    memory: string
    cpus: string
    pids: int
    tmpfsSize: string
    env: seq[string]

  RunResult = object
    output: string
    exitCode: int

  # Fixed-size mirror of RunResult so results cross threads as plain bytes,
  # never as GC-managed strings.
  RunResultMsg = object
    exitCode: int32
    outputLen: int32
    output: array[MaxOutputBytes + 512, char]

  # Shared-memory job slot for one execution thread. Everything is plain data:
  # the async handler owns the allocation, the thread only writes msg and done.
  ExecJob = object
    thread: Thread[ptr ExecJob]
    done: Atomic[bool]
    codeLen: int32
    langLen: int32
    code: array[MaxCodeBytes, char]
    lang: array[64, char]
    msg: RunResultMsg

var
  execLock: Lock
  activeExecutions: int
  dbLock: Lock
  rateLock: Lock
  requestWindows: Table[string, seq[float]]
  lastRateSweep: float
  indexHtml: string
  editorJs: string
  cspHeader: string
  runtimeStatusLock: Lock
  runtimeCheckedAt: float
  runtimeStatusOk: bool
  runsTotal: Atomic[int]
  clientKey: string
  snippetCapacity: int

initLock(execLock)
initLock(dbLock)
initLock(rateLock)
initLock(runtimeStatusLock)

proc initDb() =
  acquire(dbLock)
  try:
    createDir(DataRoot)
    let db = open(DbPath, "", "", "")
    try:
      db.exec(sql"""
        CREATE TABLE IF NOT EXISTS snippets (
          id TEXT PRIMARY KEY,
          code TEXT NOT NULL,
          language TEXT NOT NULL,
          created_at INTEGER NOT NULL DEFAULT 0
        )
      """)
      let cols = db.getAllRows(sql"PRAGMA table_info(snippets)")
      if not cols.anyIt(it[1] == "created_at"):
        db.exec(sql"ALTER TABLE snippets ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0")
      if not cols.anyIt(it[1] == "client"):
        db.exec(sql"ALTER TABLE snippets ADD COLUMN client TEXT NOT NULL DEFAULT ''")
        db.exec(sql"ALTER TABLE snippets ADD COLUMN bytes INTEGER NOT NULL DEFAULT 0")
        db.exec(sql"UPDATE snippets SET bytes = length(CAST(code AS BLOB)) + ?", SnippetOverhead)
      db.exec(sql"CREATE INDEX IF NOT EXISTS idx_snippets_client ON snippets (client, bytes)")
      db.exec(sql"DELETE FROM snippets WHERE created_at > 0 AND created_at < ?", epochTime().int - SnippetTtlDays * 24 * 60 * 60)
    finally:
      db.close()
  finally:
    release(dbLock)

proc loadClientKey(): string =
  # Keyed hashes keep client addresses out of the snippet database.
  if not fileExists(ClientKeyPath):
    writeFile(ClientKeyPath, "")
    setFilePermissions(ClientKeyPath, {fpUserRead, fpUserWrite})
    writeFile(ClientKeyPath, cast[string](urandom(32)))
  result = readFile(ClientKeyPath)
  if result.len != 32:
    quit("Invalid client key file: " & ClientKeyPath, 1)

proc logEvent(event: string, fields: JsonNode) {.gcsafe.} =
  # One JSON object per line on stdout; journald picks these up, so
  # `journalctl -u nimplayground -o cat | jq` gives structured history.
  fields["event"] = %event
  fields["time"] = %now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
  {.cast(gcsafe).}:
    echo $fields

proc randomHex(byteCount: int): string =
  const hex = "0123456789abcdef"
  let bytes = urandom(byteCount)
  result = newStringOfCap(byteCount * 2)
  for b in bytes:
    result.add(hex[int(b shr 4)])
    result.add(hex[int(b and 0x0f)])

proc isAllowedLanguage(language: string): bool =
  language in AllowedLanguages

proc isHexId(id: string): bool =
  result = id.len == 32
  if not result:
    return
  for ch in id:
    if ch notin {'0'..'9', 'a'..'f'}:
      return false

proc inlineContentHashes(html, tag: string): seq[string] =
  # CSP hashes for every non-empty inline <script>/<style> block, matching
  # what the browser hashes: the exact bytes between the tags.
  var searchFrom = 0
  while true:
    let openIdx = html.find("<" & tag, searchFrom)
    if openIdx < 0:
      break
    let contentStart = html.find('>', openIdx)
    if contentStart < 0:
      break
    let closeIdx = html.find("</" & tag & ">", contentStart)
    if closeIdx < 0:
      break
    let content = html[contentStart + 1 ..< closeIdx]
    if content.len > 0:
      result.add("'sha256-" & base64.encode(sha256.digest(content).data) & "'")
    searchFrom = closeIdx + 1

proc buildCsp(html: string): string =
  # Inline scripts are allowed by hash; styles by a per-request nonce, because
  # CodeMirror injects its own <style> elements at runtime (the nonce is also
  # set on the static <style> block and forwarded to CodeMirror).
  result = "default-src 'none'"
  result &= "; script-src 'self'"
  for hash in inlineContentHashes(html, "script"):
    result &= " " & hash
  result &= "; style-src 'self' 'nonce-__CSP_NONCE__'"
  result &= "; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; object-src 'none'"

proc securityHeaders(): ResponseHeaders =
  result = initResponseHeaders({
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
  })

proc shellQuote(value: string): string =
  "'" & value.replace("'", "'\\''") & "'"

proc sandboxUser(): string =
  getEnv("SANDBOX_UID", "997") & ":" & getEnv("SANDBOX_GID", "986")

proc sandboxRuntime(): string =
  getEnv("SANDBOX_RUNTIME", "runsc").strip()

proc brokerRequest(request: JsonNode): JsonNode =
  let socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
  try:
    socket.connectUnix(getEnv("SANDBOX_BROKER"))
    socket.send($request & "\n")
    let response = socket.recvLine(timeout = 50000, maxLength = MaxBrokerMessage)
    if response.len == 0 or response.len >= MaxBrokerMessage:
      raise newException(IOError, "Invalid broker response")
    result = parseJson(response)
  finally:
    socket.close()

proc probeSandboxRuntime(): bool =
  if getEnv("SANDBOX_BROKER").len > 0:
    acquire(execLock)
    let busy = activeExecutions >= MaxConcurrentExecutions
    release(execLock)
    if busy:
      return true
    try:
      return brokerRequest(%*{"operation": "health"}){"ok"}.getBool()
    except CatchableError:
      return false
  let runtime = sandboxRuntime()
  if runtime.len == 0:
    return true
  let (output, exitCode) = execCmdEx("docker info --format '{{json .Runtimes}}' 2>/dev/null")
  exitCode == 0 and output.contains("\"" & runtime & "\"")

proc sandboxRuntimeAvailable(): bool {.gcsafe.} =
  # Probing shells out to the Docker CLI, so cache the result briefly to keep
  # /healthz and per-run checks from blocking the event loop.
  {.cast(gcsafe).}:
    acquire(runtimeStatusLock)
    if epochTime() - runtimeCheckedAt < RuntimeCheckCacheSeconds:
      result = runtimeStatusOk
      release(runtimeStatusLock)
      return
    release(runtimeStatusLock)

    let ok = probeSandboxRuntime()
    acquire(runtimeStatusLock)
    runtimeStatusOk = ok
    runtimeCheckedAt = epochTime()
    release(runtimeStatusLock)
    result = ok

proc clientIp(ctx: Context): string =
  # Trust only X-Real-IP: Nginx overwrites it on every proxied request,
  # while X-Forwarded-For is client-controlled and would let callers pick
  # their own rate-limit identity.
  let headers = ctx.request.headers
  if headers.hasKey("X-Real-IP"):
    return headers["X-Real-IP", 0].strip()
  ctx.request.hostName()

proc network(ip: string, prefixBytes: int): string =
  # One IPv6 subscriber has a whole network, so a single address identifies nobody.
  try:
    var address = parseIpAddress(ip)
    if address.family == IpAddressFamily.IPv4:
      return $address
    const mapped = [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
    if address.address_v6[0 .. 11] == mapped:
      return address.address_v6[12 .. 15].join(".")
    for i in prefixBytes .. 15:
      address.address_v6[i] = 0
    $address & "/" & $(prefixBytes * 8)
  except ValueError:
    ip

proc snippetClient(ctx: Context): string =
  # An IPv4 address or an IPv6 /48, the most one subscriber usually gets.
  ($sha256.hmac(clientKey, network(clientIp(ctx), 6)))[0 .. 31].toLowerAscii()

proc allowRequest(ctx: Context, bucket: string, limit: int): bool =
  let now = epochTime()
  let cutoff = now - 60.0
  let key = bucket & ":" & network(clientIp(ctx), 8)

  acquire(rateLock)
  try:
    if now - lastRateSweep >= 60.0:
      lastRateSweep = now
      var stale: seq[string]
      for existing, window in requestWindows:
        if not window.anyIt(it >= cutoff):
          stale.add(existing)
      for existing in stale:
        requestWindows.del(existing)

    var window = requestWindows.getOrDefault(key, @[])
    window = window.filterIt(it >= cutoff)
    result = window.len < limit
    if result:
      window.add(now)
    else:
      logEvent("rate_limited", %*{"bucket": bucket, "ip": clientIp(ctx)})
    if window.len == 0:
      requestWindows.del(key)
    else:
      requestWindows[key] = window
  finally:
    release(rateLock)

proc wantsJson(ctx: Context): bool =
  ctx.request.contentType().toLowerAscii().startsWith("application/json")

proc errorResponse(message: string, code: HttpCode): Response =
  jsonResponse(%*{"message": message}, code, headers = securityHeaders())

proc tryAcquireExecution(): bool {.gcsafe.} =
  acquire(execLock)
  if activeExecutions >= MaxConcurrentExecutions:
    release(execLock)
    return false
  inc activeExecutions
  release(execLock)
  true

proc releaseExecution() {.gcsafe.} =
  acquire(execLock)
  if activeExecutions > 0:
    dec activeExecutions
  release(execLock)

proc getSpec(language: string): SandboxSpec =
  case language
  of "python":
    SandboxSpec(
      fileName: "snippet.py",
      image: "python:3.13-alpine",
      command: "python -u /app/snippet.py",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp", "PYTHONDONTWRITEBYTECODE=1"]
    )
  of "javascript":
    SandboxSpec(
      fileName: "snippet.js",
      image: "node:24-alpine",
      command: "node /app/snippet.js",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp"]
    )
  of "ruby":
    SandboxSpec(
      fileName: "snippet.rb",
      image: "ruby:3.4-alpine",
      command: "ruby /app/snippet.rb",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp"]
    )
  of "php":
    SandboxSpec(
      fileName: "snippet.php",
      image: "php:8.4-cli-alpine",
      command: "php /app/snippet.php",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp"]
    )
  of "lua":
    SandboxSpec(
      fileName: "snippet.lua",
      image: "lua-playground",
      command: "lua /app/snippet.lua",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp"]
    )
  of "perl":
    SandboxSpec(
      fileName: "snippet.pl",
      image: "perl:5.40-slim",
      command: "perl /app/snippet.pl",
      timeoutSeconds: 10,
      memory: "64m",
      cpus: "0.5",
      pids: 64,
      tmpfsSize: "32m",
      env: @["HOME=/tmp"]
    )
  of "c":
    SandboxSpec(
      fileName: "snippet.c",
      image: "gcc:14",
      command: "cd /tmp && cp /app/snippet.c . && gcc snippet.c -O0 -pipe -o prog && ./prog",
      timeoutSeconds: 15,
      memory: "128m",
      cpus: "1.0",
      pids: 64,
      tmpfsSize: "64m",
      env: @["HOME=/tmp"]
    )
  of "cpp":
    SandboxSpec(
      fileName: "snippet.cpp",
      image: "gcc:14",
      command: "cd /tmp && cp /app/snippet.cpp . && g++ snippet.cpp -O0 -pipe -o prog && ./prog",
      timeoutSeconds: 15,
      memory: "128m",
      cpus: "1.0",
      pids: 64,
      tmpfsSize: "64m",
      env: @["HOME=/tmp"]
    )
  of "rust":
    SandboxSpec(
      fileName: "snippet.rs",
      image: "rust:1-alpine",
      command: "cd /tmp && cp /app/snippet.rs . && rustc snippet.rs -o prog && ./prog",
      timeoutSeconds: 35,
      memory: "256m",
      cpus: "1.0",
      pids: 64,
      tmpfsSize: "128m",
      env: @["HOME=/tmp"]
    )
  of "go":
    SandboxSpec(
      fileName: "snippet.go",
      image: "golang:1.25-alpine",
      command: "cd /tmp && cp /app/snippet.go . && go build -trimpath -o prog snippet.go && ./prog",
      timeoutSeconds: 35,
      memory: "256m",
      cpus: "1.0",
      pids: 256,
      tmpfsSize: "128m",
      env: @["HOME=/tmp", "GOCACHE=/tmp/.cache", "GO111MODULE=off", "CGO_ENABLED=0", "GOPROXY=off", "GOSUMDB=off"]
    )
  of "java":
    SandboxSpec(
      fileName: "Snippet.java",
      image: "eclipse-temurin:25-jdk-alpine",
      command: "cd /tmp && cp /app/Snippet.java . && javac Snippet.java && java -Xmx96m -XX:ActiveProcessorCount=1 Snippet",
      timeoutSeconds: 25,
      memory: "384m",
      cpus: "1.0",
      pids: 128,
      tmpfsSize: "128m",
      env: @["HOME=/tmp"]
    )
  of "nim":
    SandboxSpec(
      fileName: "snippet.nim",
      image: "nimlang/nim:2.2.4-alpine",
      command: "cd /tmp && cp /app/snippet.nim . && nim c --hints:off --verbosity:0 -d:release -o:prog snippet.nim && ./prog",
      timeoutSeconds: 35,
      memory: "256m",
      cpus: "1.0",
      pids: 128,
      tmpfsSize: "128m",
      env: @["HOME=/tmp"]
    )
  of "python-ds":
    SandboxSpec(
      fileName: "snippet.py",
      image: "python-ds",
      command: "python -u /app/snippet.py",
      timeoutSeconds: 10,
      memory: "128m",
      cpus: "1.0",
      pids: 128,
      tmpfsSize: "64m",
      env: @["HOME=/tmp", "PYTHONDONTWRITEBYTECODE=1", "MPLCONFIGDIR=/tmp"]
    )
  of "cpp-drogon":
    SandboxSpec(
      fileName: "snippet.cpp",
      image: "cpp-drogon",
      command: "cd /tmp && cp /app/snippet.cpp . && g++ -O0 -std=c++17 snippet.cpp -I/usr/include/jsoncpp -ldrogon -ltrantor -ljsoncpp -luuid -lz -lssl -lcrypto -lcares -lpq -lhiredis -lsqlite3 -lmariadb -lpthread -o prog && ./prog",
      timeoutSeconds: 35,
      memory: "512m",
      cpus: "1.0",
      pids: 256,
      tmpfsSize: "256m",
      env: @["HOME=/tmp"]
    )
  else:
    raise newException(ValueError, "unsupported language")

proc dockerCommand(spec: SandboxSpec, execDir, containerName: string): string =
  var args = @["run"]
  let runtime = sandboxRuntime()
  if runtime.len > 0:
    args.add("--runtime")
    args.add(runtime)
  args.add(@[
    "--rm",
    "--name", containerName,
    "-i",
    "--user", sandboxUser(),
    "--cap-drop", "ALL",
    "--security-opt", "no-new-privileges",
    "--security-opt", "apparmor=docker-default",
    "--network", "none",
    "--ipc", "none",
    "--read-only",
    "--pids-limit", $spec.pids,
    "--ulimit", "nofile=256:256",
    "--memory", spec.memory,
    "--cpus", spec.cpus,
    "-v", execDir & ":/app:ro",
    "--tmpfs", "/tmp:rw,exec,nosuid,nodev,size=" & spec.tmpfsSize,
    "--tmpfs", "/run:rw,nosuid,nodev,noexec,size=1m"
  ])
  for item in spec.env:
    args.add("-e")
    args.add(item)
  if getEnv("NIM_PRIVILEGED_RUNNER") == "1":
    let (id, status) = execCmdEx("docker image inspect --format '{{.Id}}' " & shellQuote(spec.image))
    let pinned = id.strip()
    if status != 0 or pinned.len != 71 or not pinned.startsWith("sha256:") or
        not pinned[7 .. ^1].allCharsInSet(HexDigits):
      raise newException(IOError, "Required sandbox image is not provisioned")
    args.add("--pull=never")
    args.add(pinned)
  else:
    args.add(spec.image)
  args.add("sh")
  args.add("-c")
  args.add(spec.command)

  "docker " & args.map(shellQuote).join(" ")

proc cleanupContainer(containerName: string) =
  if containerName.len > 0:
    discard execCmdEx("docker rm -f " & shellQuote(containerName))

proc cleanupStaleSandboxes() =
  discard execCmdEx("docker ps -aq --filter name=^/nim_pg_ | xargs -r docker rm -f")
  createDir(SandboxRoot)
  setFilePermissions(SandboxRoot, {fpUserRead, fpUserWrite, fpUserExec})
  for kind, path in walkDir(SandboxRoot):
    if kind == pcDir and splitFile(path).name.startsWith("nim_pg_"):
      try:
        setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(path)
      except CatchableError:
        echo "stale sandbox cleanup error: ", getCurrentExceptionMsg()

proc executeCode(code, language: string): RunResult {.gcsafe.} =
  if code.len > MaxCodeBytes:
    result.output = "[Error] Code exceeds 64KB limit."
    result.exitCode = 2
    return

  if not tryAcquireExecution():
    result.output = "[Error] Sandbox is busy. Try again shortly."
    result.exitCode = 429
    return

  if not sandboxRuntimeAvailable():
    result.output = "[Error] Sandbox runtime is not available. Check SANDBOX_RUNTIME and Docker runtimes."
    result.exitCode = 503
    releaseExecution()
    return

  let spec = getSpec(language)
  let token = randomHex(8)
  let execDir = absolutePath(SandboxRoot / ("nim_pg_" & token))
  let containerName = "nim_pg_" & token

  try:
    createDir(SandboxRoot)
    setFilePermissions(SandboxRoot, {fpUserRead, fpUserWrite, fpUserExec})
    createDir(execDir)
    let sourceFile = execDir / spec.fileName
    writeFile(sourceFile, code)
    setFilePermissions(sourceFile, {fpUserRead, fpGroupRead, fpOthersRead})
    setFilePermissions(execDir, {fpUserRead, fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

    let rawCmd = dockerCommand(spec, execDir, containerName)
    let command = "set -o pipefail; timeout -k 2s " & $spec.timeoutSeconds & "s " &
      rawCmd & " 2>&1 | head -c " & $MaxOutputBytes

    let startedAt = epochTime()
    let (output, exitCode) = execCmdEx("bash -c " & shellQuote(command) & " 2>/dev/null")
    let elapsed = epochTime() - startedAt
    result.output = output
    result.exitCode = exitCode

    # 137 (SIGKILL) can mean either the timeout escalation or the cgroup OOM
    # killer; the container is already gone (--rm), so use elapsed time to
    # tell them apart.
    if exitCode == 124 or (exitCode == 125 and output.len == 0) or
        (exitCode == 137 and elapsed >= spec.timeoutSeconds.float - 0.5):
      result.output &= "\n[Error] Execution timed out (limit: " & $spec.timeoutSeconds & "s)."
    elif exitCode == 137:
      result.output &= "\n[Error] Execution was killed, most likely out of memory (limit: " & spec.memory & ")."
    elif output.len >= MaxOutputBytes:
      result.output &= "\n[Error] Output exceeded limit (64KB)."
  finally:
    cleanupContainer(containerName)
    if dirExists(execDir):
      try:
        setFilePermissions(execDir, {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(execDir)
      except CatchableError:
        stderr.writeLine("sandbox cleanup error: ", getCurrentExceptionMsg())
    releaseExecution()

proc executeViaBroker(code, language: string): RunResult {.gcsafe.} =
  if not tryAcquireExecution():
    return RunResult(output: "[Error] Sandbox is busy. Try again shortly.", exitCode: 429)
  try:
    {.cast(gcsafe).}:
      let response = brokerRequest(%*{"operation": "run", "language": language, "code": code})
      result = RunResult(output: response{"output"}.getStr(), exitCode: response{"exitCode"}.getInt(1))
  except CatchableError:
    result = RunResult(output: "[Error] Sandbox runner unavailable.", exitCode: 503)
  finally:
    releaseExecution()

proc toMsg(r: RunResult): RunResultMsg =
  result.exitCode = r.exitCode.int32
  let n = min(r.output.len, result.output.len)
  result.outputLen = n.int32
  if n > 0:
    copyMem(addr result.output[0], unsafeAddr r.output[0], n)

proc toRunResult(m: RunResultMsg): RunResult =
  result.exitCode = m.exitCode.int
  result.output = newString(m.outputLen)
  if m.outputLen > 0:
    copyMem(addr result.output[0], unsafeAddr m.output[0], m.outputLen)

proc runCodeWorker(code, language: string): RunResultMsg {.gcsafe, raises: [].} =
  try:
    if getEnv("SANDBOX_BROKER").len > 0:
      result = toMsg(executeViaBroker(code, language))
    else:
      result = toMsg(executeCode(code, language))
  except CatchableError:
    result = toMsg(RunResult(output: "[Error] Internal execution failure.", exitCode: 1))

proc execJobProc(job: ptr ExecJob) {.thread.} =
  var code = newString(job.codeLen)
  if job.codeLen > 0:
    copyMem(addr code[0], addr job.code[0], job.codeLen)
  var language = newString(job.langLen)
  if job.langLen > 0:
    copyMem(addr language[0], addr job.lang[0], job.langLen)
  job.msg = runCodeWorker(code, language)
  job.done.store(true, moRelease)

proc parsePayload(body: string; code, language: var string): bool =
  try:
    let bodyNode = parseJson(body)
    code = bodyNode{"code"}.getStr()
    language = bodyNode{"language"}.getStr()
    result = code.len > 0 and isAllowedLanguage(language)
  except CatchableError:
    result = false

proc index(ctx: Context) {.async.} =
  {.cast(gcsafe).}:
    let nonce = randomHex(16)
    var headers = securityHeaders()
    headers["Content-Security-Policy"] = cspHeader.replace("__CSP_NONCE__", nonce)
    resp htmlResponse(indexHtml.replace("__CSP_NONCE__", nonce), headers = headers)

proc editorAsset(ctx: Context) {.async.} =
  {.cast(gcsafe).}:
    if editorJs.len == 0:
      resp errorResponse("Not found", Http404)
      return
    var headers = securityHeaders()
    headers["Cache-Control"] = "public, max-age=31536000, immutable"
    var response = plainTextResponse(editorJs, Http200, headers = headers)
    response.headers["Content-Type"] = "application/javascript; charset=utf-8"
    resp response

proc health(ctx: Context) {.async.} =
  var allowed: bool
  {.cast(gcsafe).}:
    allowed = allowRequest(ctx, "health", HealthRequestsPerMinute)
  if not allowed:
    var response = errorResponse("Too many health requests", Http429)
    response.headers["Retry-After"] = "60"
    resp response
    return

  let runtime = sandboxRuntime()
  let runtimeReady = sandboxRuntimeAvailable()
  var active: int
  var total: int
  {.cast(gcsafe).}:
    acquire(execLock)
    active = activeExecutions
    release(execLock)
    total = runsTotal.load(moRelaxed)
  resp jsonResponse(%*{
    "ok": runtimeReady,
    "sandboxRuntime": runtime,
    "sandboxRuntimeReady": runtimeReady,
    "maxCodeBytes": MaxCodeBytes,
    "maxOutputBytes": MaxOutputBytes,
    "maxConcurrentExecutions": MaxConcurrentExecutions,
    "activeExecutions": active,
    "totalRuns": total
  }, if runtimeReady: Http200 else: Http503, headers = securityHeaders())

proc getSnippet(ctx: Context) {.async.} =
  var allowed: bool
  {.cast(gcsafe).}:
    allowed = allowRequest(ctx, "snippet-read", SnippetReadRequestsPerMinute)
  if not allowed:
    var response = errorResponse("Too many snippet requests", Http429)
    response.headers["Retry-After"] = "60"
    resp response
    return

  let id = ctx.getPathParams("id")
  if not isHexId(id):
    resp errorResponse("Snippet not found", Http404)
    return

  acquire(dbLock)
  try:
    let db = open(DbPath, "", "", "")
    try:
      let cutoff = epochTime().int - SnippetTtlDays * 24 * 60 * 60
      let row = db.getRow(sql"SELECT code, language FROM snippets WHERE id = ? AND (created_at = 0 OR created_at >= ?)", id, cutoff)
      if row[0] == "":
        resp errorResponse("Snippet not found", Http404)
      else:
        resp jsonResponse(%*{"code": row[0], "language": row[1]}, headers = securityHeaders())
    finally:
      db.close()
  finally:
    release(dbLock)

proc saveSnippet(ctx: Context) {.async.} =
  if not wantsJson(ctx):
    resp errorResponse("Content-Type must be application/json", Http415)
    return
  var allowed: bool
  {.cast(gcsafe).}:
    allowed = allowRequest(ctx, "snippet", SnippetRequestsPerMinute)
  if not allowed:
    var response = errorResponse("Too many snippet requests", Http429)
    response.headers["Retry-After"] = "60"
    resp response
    return

  var code, language: string
  if not parsePayload(ctx.request.body, code, language):
    resp errorResponse("Invalid request", Http400)
    return
  if code.len > MaxCodeBytes:
    resp errorResponse("Code exceeds 64KB limit", Http413)
    return

  acquire(dbLock)
  try:
    let db = open(DbPath, "", "", "")
    try:
      # dbLock makes the check and the insert one step for concurrent requests.
      var client: string
      var capacity: int
      {.cast(gcsafe).}:
        client = snippetClient(ctx)
        capacity = snippetCapacity
      let bytes = code.len + SnippetOverhead
      let total = db.getValue(sql"SELECT COALESCE(SUM(bytes), 0) FROM snippets").parseInt() + bytes
      if total > capacity:
        resp errorResponse("Snippet storage is full. Try again later.", Http503)
        return
      let held = db.getValue(sql"SELECT COALESCE(SUM(bytes), 0) FROM snippets WHERE client = ?", client).parseInt() + bytes
      if held > (if total > capacity div 4 * 3: capacity div 256 else: capacity div 16):
        var response = errorResponse("Your network has used its share of snippet storage. Snippets expire after 30 days.", Http429)
        response.headers["Retry-After"] = "3600"
        resp response
        return
      for attempt in 0 ..< 5:
        let id = randomHex(16)
        try:
          db.exec(sql"INSERT INTO snippets (id, code, language, created_at, client, bytes) VALUES (?, ?, ?, ?, ?, ?)",
            id, code, language, epochTime().int, client, bytes)
          {.cast(gcsafe).}:
            logEvent("snippet_saved", %*{"id": id, "language": language, "bytes": code.len, "ip": clientIp(ctx)})
          resp jsonResponse(%*{"id": id}, headers = securityHeaders())
          return
        except DbError:
          if attempt == 4:
            raise
      resp errorResponse("Error saving snippet", Http500)
    finally:
      db.close()
  except CatchableError:
    resp errorResponse("Error saving snippet", Http500)
  finally:
    release(dbLock)

proc purgeExpiredSnippets() {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire(dbLock)
    try:
      let db = open(DbPath, "", "", "")
      try:
        db.exec(sql"DELETE FROM snippets WHERE created_at > 0 AND created_at < ?", epochTime().int - SnippetTtlDays * 24 * 60 * 60)
        let purged = db.getValue(sql"SELECT changes()")
        if purged != "0" and purged.len > 0:
          logEvent("snippets_purged", %*{"count": purged.parseInt()})
      finally:
        db.close()
    finally:
      release(dbLock)

proc maintenanceLoop() {.async.} =
  while true:
    await sleepAsync(SnippetPurgeIntervalSeconds * 1000)
    try:
      purgeExpiredSnippets()
    except CatchableError:
      echo "snippet purge error: ", getCurrentExceptionMsg()

proc runCode(ctx: Context) {.async.} =
  if not wantsJson(ctx):
    resp errorResponse("Content-Type must be application/json", Http415)
    return
  var allowed: bool
  {.cast(gcsafe).}:
    allowed = allowRequest(ctx, "run", RunRequestsPerMinute)
  if not allowed:
    var response = errorResponse("Too many execution requests", Http429)
    response.headers["Retry-After"] = "60"
    resp response
    return

  var code, language: string
  if not parsePayload(ctx.request.body, code, language):
    resp errorResponse("Invalid request", Http400)
    return
  if code.len > MaxCodeBytes:
    resp errorResponse("Code exceeds 64KB limit", Http413)
    return

  try:
    let startedAt = epochTime()
    let job = cast[ptr ExecJob](allocShared0(sizeof(ExecJob)))
    job.codeLen = int32(min(code.len, MaxCodeBytes))
    if job.codeLen > 0:
      copyMem(addr job.code[0], unsafeAddr code[0], job.codeLen)
    job.langLen = int32(min(language.len, job.lang.len))
    if job.langLen > 0:
      copyMem(addr job.lang[0], unsafeAddr language[0], job.langLen)
    try:
      createThread(job.thread, execJobProc, job)
    except CatchableError:
      deallocShared(job)
      raise
    while not job.done.load(moAcquire):
      await sleepAsync(20)
    joinThread(job.thread)
    let execResult = toRunResult(job.msg)
    deallocShared(job)
    let durationMs = int((epochTime() - startedAt) * 1000)
    if execResult.exitCode == 429:
      var response = errorResponse(execResult.output, Http429)
      response.headers["Retry-After"] = "5"
      resp response
    elif execResult.exitCode == 503:
      resp errorResponse(execResult.output, Http503)
    else:
      {.cast(gcsafe).}:
        discard runsTotal.fetchAdd(1, moRelaxed)
        logEvent("run", %*{
          "language": language,
          "durationMs": durationMs,
          "exitCode": execResult.exitCode,
          "outputBytes": execResult.output.len,
          "ip": clientIp(ctx)
        })
      resp jsonResponse(%*{"output": execResult.output, "exitCode": execResult.exitCode, "durationMs": durationMs}, headers = securityHeaders())
  except CatchableError:
    echo "runCode error: ", getCurrentExceptionMsg()
    resp errorResponse("Error processing request", Http500)

proc serveBrokerRequest() =
  # A systemd socket activates one process for each connection, with a global
  # connection limit. Only these two schemas are accepted; the caller cannot
  # select an image, host path, runtime, capabilities or Docker command.
  try:
    var body = ""
    var ended = false
    while body.len < MaxBrokerMessage and not endOfFile(stdin):
      let ch = stdin.readChar()
      if ch == '\n':
        ended = true
        break
      body.add(ch)
    if not ended:
      raise newException(ValueError, "Invalid request length")
    let request = parseJson(body)
    if request.kind != JObject:
      raise newException(ValueError, "Invalid request")
    let operation = request{"operation"}.getStr()
    if operation == "health" and request.len == 1:
      echo $(%*{"ok": sandboxRuntimeAvailable()})
    elif operation == "run" and request.len == 3 and
        request.hasKey("language") and request.hasKey("code"):
      let language = request{"language"}.getStr()
      let code = request{"code"}.getStr()
      if not isAllowedLanguage(language) or code.len == 0 or code.len > MaxCodeBytes:
        raise newException(ValueError, "Invalid language or code")
      let response = executeCode(code, language)
      echo $(%*{"output": response.output, "exitCode": response.exitCode})
    else:
      raise newException(ValueError, "Unsupported request")
  except CatchableError:
    echo $(%*{"output": "[Error] Sandbox request failed.", "exitCode": 503})

proc readPort(): Port =
  let raw = getEnv("PORT", "8888")
  var value: int
  try:
    value = raw.parseInt()
  except ValueError:
    quit("Invalid PORT value: " & raw, 1)
  if value < 1 or value > 65535:
    quit("PORT out of range: " & raw, 1)
  Port(value)

if paramCount() == 1 and paramStr(1) == "--broker":
  serveBrokerRequest()
  quit(0)
if getEnv("SANDBOX_BROKER").len == 0:
  cleanupStaleSandboxes()
initDb()
clientKey = loadClientKey()
snippetCapacity = getEnv("SNIPPET_CAPACITY_BYTES", $DefaultSnippetCapacity).parseInt()
indexHtml = readFile("public/index.html")
if fileExists("public/editor.js"):
  editorJs = readFile("public/editor.js")
let editorVersion =
  if editorJs.len > 0: ($sha256.digest(editorJs)).toLowerAscii()[0 .. 11]
  else: "0"
indexHtml = indexHtml.replace("__EDITOR_V__", editorVersion)
cspHeader = buildCsp(indexHtml)
logEvent("startup", %*{"port": readPort().int, "runtime": sandboxRuntime(), "maxConcurrent": MaxConcurrentExecutions, "editorVersion": editorVersion})

let settings = newSettings(address = "127.0.0.1", port = readPort(), debug = false)
var app = newApp(settings = settings)
app.addRoute("/", index, HttpGet)
app.addRoute("/assets/editor.js", editorAsset, HttpGet)
app.addRoute("/healthz", health, HttpGet)
app.addRoute("/run", runCode, HttpPost)
app.addRoute("/snippet", saveSnippet, HttpPost)
app.addRoute("/snippet/{id}", getSnippet, HttpGet)
asyncCheck maintenanceLoop()
app.run()
