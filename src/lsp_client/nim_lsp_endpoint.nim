import ./lsp_types
import chronos, chronos/asyncproc, chronos/streams/asyncstream, os, strutils, parseutils
import nim_jsonrpc_protocol
from osproc import execProcess, ProcessOption
import json
import oolib

proc skipWhitespace(x: string, pos: int): int =
  result = pos
  while result < x.len and x[result] in Whitespace:
    inc result

proc findNimSourceDir(): string =
  let envPath = getEnv("NIM_PATH")
  if envPath.len > 0 and fileExists(envPath / "config" / "nim.cfg"):
    return envPath
  let nimExe = findExe("nim")
  if nimExe.len > 0:
    let parent = nimExe.parentDir.parentDir
    if fileExists(parent / "config" / "nim.cfg"):
      return parent
  if nimExe.len > 0:
    let verOut = execProcess(nimExe, args = ["--version"], options = {poUsePath})
    let marker = "Version "
    let idx = strutils.find(verOut, marker)
    if idx != -1:
      let start = idx + marker.len
      var stop = start
      while stop < verOut.len and verOut[stop] notin Whitespace:
        inc stop
      let candidate = getHomeDir() / ".choosenim" / "toolchains" / ("nim-" & verOut[start ..< stop])
      if fileExists(candidate / "config" / "nim.cfg"):
        return candidate

class pub LspNimEndpoint:
  var
    id: int = 0
    process: AsyncProcessRef
    input: AsyncStreamReader
    output: AsyncStreamWriter
    err: AsyncStreamReader

  proc `new`() =
    self.process = nil
    self.input = nil
    self.output = nil
    self.err = nil

  proc setProcess*(p: AsyncProcessRef) =
    self.process = p
    self.input = self.process.stdoutStream()
    self.output = self.process.stdinStream()
    self.err = self.process.stderrStream()

  proc startProcess*() {.async.} =
    let nimDir = findNimSourceDir()
    let args = if nimDir.len > 0: @[nimDir] else: newSeq[string]()
    let process = await startProcess(
      findExe("nimlsp"),
      arguments = args,
      options = {},
      stdoutHandle = AsyncProcess.Pipe,
      stderrHandle = AsyncProcess.Pipe,
      stdinHandle = AsyncProcess.Pipe,
    )
    self.setProcess(process)

  proc getId*(): int =
    self.id

  proc incId*() =
    inc self.id

  proc exitCode*(): int =
    let code = self.process.peekExitCode()
    if code.isOk():
      code.get()
    else:
      -1

  proc stopProcess*() =
    if not self.process.isNil and self.exitCode == -1:
      discard self.process.kill()

  proc waitExitCode*(timeoutMs: int): Future[int] {.async.} =
    let deadline = Moment.now() + milliseconds(timeoutMs)
    while Moment.now() < deadline:
      let code = self.exitCode
      if code != -1:
        return code
      await sleepAsync(milliseconds(20))
    result = self.exitCode

  proc write*(p: pointer, len: int): Future[int] {.async.} =
    await self.output.write(p, len)
    result = len

  proc readError*(): Future[string] {.async.} =
    try:
      let data = await self.err.read()
      result = ""
      for b in data:
        result.add(char(b))
    except CatchableError:
      result = ""

  proc readMessage*(): Future[string] {.async.} =
    # Note: nimlsp debug build will produce debug info to stdout
    var contentLen = -1
    var headerStarted = false
    while true:
      let ln = await self.input.readLine()
      if ln.len != 0:
        let sep = ln.find(':')
        if sep == -1:
          headerStarted = false
          contentLen = -1
          continue

        let valueStart = ln.skipWhitespace(sep + 1)
        case ln[0 ..< sep]
        of "Content-Type":
          if ln.find("utf-8", valueStart) == -1 and ln.find("utf8", valueStart) == -1:
            raise newException(UnsupportedEncoding, "only utf-8 is supported")
        of "Content-Length":
          if parseInt(ln, contentLen, valueStart) == 0:
            raise newException(
              MalformedFrame, "invalid Content-Length: " & ln.substr(valueStart)
            )
        else:
          # Unrecognized headers are ignored
          continue
        headerStarted = true
      elif not headerStarted:
        if self.input.atEof():
          raise newException(IOError, "nimlsp closed stdout unexpectedly")
        continue
      else:
        if contentLen != -1:
          let data = await self.input.read(contentLen)
          if data.len != contentLen:
            raise newException(IOError, "nimlsp closed stdout mid-message")
          result = ""
          for b in data:
            result.add(char(b))
          when defined(debugCommunication):
            stderr.write(result)
            stderr.write("\n")
          return result
        else:
          raise newException(IOError, "missing Content-Length header")

  proc send*(str: string): Future[void] {.async.} =
    var msg: string = "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n"
    msg = msg & "Content-Length: " & $str.len & "\r\n\r\n" & str

    await self.output.write(msg)

  proc roundtrip*(str: string, expectedId = -1): Future[string] {.async.} =
    await self.send(str)
    while true:
      let msg = await self.readMessage()
      if expectedId == -1:
        return msg
      let node = parseJson(msg)
      if node.kind == JObject and node.hasKey("id") and node["id"].kind == JInt and
          node["id"].getInt() == expectedId:
        return msg

  proc sendNotification*(`method`: string): Future[void] {.async.} =
    let jo = initGRequest(`method` = `method`)
    let str = $ %jo
    await self.send(str)

  proc sendNotification*[T](`method`: string, params: T): Future[void] {.async.} =
    let jo = initGRequest(`method` = `method`, params = cast[JsonNode](params))
    let str = $ %jo
    await self.send(str)

  proc callMethod*(`method`: string): Future[string] {.async.} =
    let id = self.getId()
    self.incId()
    let jo = initGRequest(id = id, `method` = `method`)
    let str = $ %jo
    result = await self.roundtrip(str, id)

  proc callMethod*[T](`method`: string, params: T): Future[string] {.async.} =
    let id = self.getId()
    self.incId()
    let jo = initGRequest(id = id, `method` = `method`, params = cast[JsonNode](params))
    let str = $ %jo
    result = await self.roundtrip(str, id)
