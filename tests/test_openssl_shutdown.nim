## Run via sh tests/openssl_shutdown.sh on Linux.
import std/[asyncdispatch, os, osproc, streams, strutils]
import nim_mail
import nim_mail/private/transport

const host = "127.0.0.1"

proc abortAfterReply(port: Port) =
  let stream = newMailStream(MailLimits(), host)
  defer: stream.close()
  waitFor stream.open(host, port, true, "server.pem")
  doAssert waitFor(stream.readLine()) == "220 ready"
  waitFor stream.send("QUIT\r\n")
  doAssert waitFor(stream.readLine()) == "221 bye"

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

type Probe = object
  version, order, protocol, mode, api, action: string

proc exercise(probe: Probe, port: Port) =
  let upgrade = probe.mode == "upgrade"
  template connectClient(constructor: untyped) =
    let client = constructor(host, port, useSsl = not upgrade, startTls = upgrade,
                             caFile = "server.pem")
    when client is ImapClient | AsyncImapClient:
      run client.connect()
      if probe.action == "logout": run client.logout()
      run client.close()
    elif client is SmtpClient | AsyncSmtpClient:
      defer: client.close()
      doAssert run(client.connect(if upgrade: "local" else: "")).code == 220
      let response = run(client.quit())
      doAssert response.code == 221 and response.lines == @["bye"]
    else:
      run client.connect()
      if probe.action == "quit": run client.quit()
      run client.close()

  if probe.action == "abort":
    abortAfterReply(port)
    return
  template selectApi(sync, asynchronous: untyped) =
    if probe.api == "sync": connectClient(sync)
    else: connectClient(asynchronous)
  case probe.protocol
  of "imap": selectApi(newImapClient, newAsyncImapClient)
  of "pop3": selectApi(newPop3Client, newAsyncPop3Client)
  of "smtp": selectApi(newSmtpClient, newAsyncSmtpClient)
  else: raise newException(ValueError, "Unknown protocol")

proc measure(probe: Probe) =
  let server = startProcess(getAppDir() / "shutdown_server",
    args = [probe.version, probe.order, probe.protocol, probe.mode], options = {poStdErrToStdOut})
  defer:
    if server.running:
      server.kill()
      discard server.waitForExit()
    server.close()
  let port = Port(parseInt(server.outputStream.readLine()))
  probe.exercise(port)
  let status = server.waitForExit(6000)
  let report = server.outputStream.readAll().strip()
  if probe.action == "abort":
    doAssert status == 2 and report == "missing alerts=0", report
  else:
    doAssert status == 0 and report == "TLSv" & probe.version & " alerts=1", report

proc verify(protocol: string, actions: openArray[string], repeats, expected: int) =
  var total = 0
  for version in ["1.2", "1.3"]:
    for order in ["read-first", "send-first"]:
      for mode in ["implicit", "upgrade"]:
        for api in ["sync", "async"]:
          for action in actions:
            let probe = Probe(version: version, order: order, protocol: protocol,
                              mode: mode, api: api, action: action)
            stdout.write $probe & " "
            for session in 1..repeats:
              probe.measure()
              inc total
            echo repeats, "/", repeats, " alerts=", repeats, " unexpected EOF=0"
  doAssert total == expected
  echo protocol, " ", total, "/", expected

for version in ["1.2", "1.3"]:
  for order in ["read-first", "send-first"]:
    Probe(version: version, order: order, protocol: "smtp", mode: "implicit",
          action: "abort").measure()
    echo version, " ", order, " bare TCP rejected"

verify("imap", ["logout", "close"], 5, 160)
verify("pop3", ["quit", "close"], 1, 32)
verify("smtp", ["quit"], 1, 16)
