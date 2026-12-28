# Snippet storage shares. Starts its own server in a temporary directory with a
# 4 MiB capacity, so it needs no Docker and never touches a real database.
# Usage: SERVER_BINARY=./nimplayground ./tests/test_snippet_storage
import unittest
import db_connector/db_sqlite
import std/[httpclient, json, net, os, osproc, strutils, tempfiles]

const Large = 48_000

let binary = absolutePath(getEnv("SERVER_BINARY", "./nimplayground"))
let root = createTempDir("nim-snippets-", "")
let socket = newSocket()
socket.bindAddr(Port(0), "127.0.0.1")
let port = $socket.getLocalAddr()[1].int
socket.close()
let base = "http://127.0.0.1:" & port

proc start(): Process =
  putEnv("PORT", port)
  putEnv("SNIPPET_CAPACITY_BYTES", $(4 * 1024 * 1024))
  putEnv("SANDBOX_BROKER", "/nonexistent/runner.sock") # no code runs here
  result = startProcess(binary, workingDir = root, options = {poParentStreams})
  for _ in 0 ..< 50:
    sleep(100)
    try:
      discard newHttpClient(timeout = 1000).getContent(base & "/")
      return
    except CatchableError:
      discard
  quit("server did not start", 1)

proc save(ip: string, size = 20, extra: seq[(string, string)] = @[]): (int, JsonNode) =
  let client = newHttpClient()
  client.headers = newHttpHeaders(@{"Content-Type": "application/json", "X-Real-IP": ip} & extra)
  let res = client.request(base & "/snippet", HttpPost, body = $(%*{"code": "x".repeat(size), "language": "python"}))
  result = (res.code.int, parseJson(res.body))
  client.close()

createDir(root / "public")
writeFile(root / "public" / "index.html", "<!doctype html>")
createDir(root / "data")
block: # a database from before the shares
  let db = open(root / "data" / "snippets.db", "", "", "")
  db.exec(sql"CREATE TABLE snippets (id TEXT PRIMARY KEY, code TEXT NOT NULL, language TEXT NOT NULL)")
  db.exec(sql"INSERT INTO snippets VALUES (?, 'old code', 'python')", "a".repeat(32))
  db.close()
let server = start()

suite "Snippet storage shares":
  test "a snippet from an older database stays available":
    check newHttpClient().getContent(base & "/snippet/" & "a".repeat(32)).contains("old code")

  test "one client is stopped at its share and others continue":
    var accepted = 0
    var status = 200
    while status == 200 and accepted < 12:
      status = save("192.0.2.1", Large)[0]
      if status == 200: inc accepted
    check accepted == 5
    check status == 429
    let (code, body) = save("192.0.2.2")
    check code == 200
    check newHttpClient().getContent(base & "/snippet/" & body["id"].getStr()).contains("xxxx")

  test "an IPv6 network is one client and forwarding headers change nothing":
    for i in 1 .. 5:
      check save("2001:db8:1:" & $i & "::1", Large)[0] == 200
    check save("2001:db8:1:99::1", Large, @{"X-Forwarded-For": "198.51.100.7", "CF-Connecting-IP": "198.51.100.7"})[0] == 429
    check save("2001:db8:2::1", Large)[0] == 200

  test "under pressure a new client can still save a normal snippet":
    var refused = 0
    for client in 10 .. 30:
      for _ in 0 ..< 6:
        if save("192.0.2." & $client, Large)[0] == 429:
          inc refused
          break
    check refused == 21
    check save("203.0.113.5", Large)[0] == 429
    check save("203.0.113.5")[0] == 200

  test "the database holds a keyed hash and exact sizes":
    let db = open(root / "data" / "snippets.db", "", "", "")
    check db.getValue(sql"SELECT COUNT(*) FROM snippets WHERE bytes <> length(CAST(code AS BLOB)) + 4096") == "0"
    check db.getValue(sql"SELECT COUNT(*) FROM snippets WHERE client LIKE '%.%' OR client LIKE '%:%'") == "0"
    check db.getValue(sql"SELECT SUM(bytes) < 3.2 * 1024 * 1024 FROM snippets") == "1"
    db.close()
    check getFilePermissions(root / "data" / "client.key") == {fpUserRead, fpUserWrite}

server.terminate()
discard server.waitForExit()
removeDir(root)
if programResult != 0: quit(programResult)
