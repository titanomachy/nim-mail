# Included by test_tls so these tests share its temporary CA.
import std/asyncnet
{.compile: "shutdown_send.c".}
{.passL: "-Wl,--wrap=send".}

type Fault = enum disabled, oneByte, blocked, writeError, brokenPipe
proc armSend(fault: cint) {.importc, cdecl.}
proc sendCalls(): cint {.importc, cdecl.}
proc sendTarget(): cint {.importc, cdecl.}
proc sentExactlyOnce(): cint {.importc, cdecl.}

proc readyStream(port: Port, limits: MailLimits): MailStream =
  result = newMailStream(limits, Loopback)
  waitFor result.open(Loopback, port, true, directory / "trusted.pem")
  require waitFor(result.readLine()) == "done"

proc shutdownWrites() =
  suite "TLS shutdown writes":
    let opening = @[serverTls(), reply("done\r\n")]
    for mode in [oneByte, blocked, writeError]:
      let fault = mode
      test $fault:
        let ending = if fault == oneByte: expectTlsShutdown() else: pauseMs(200)
        withServer(opening & @[ending], port):
          let stream = readyStream(port, MailLimits(readTimeoutMs: 120, sessionTimeoutMs: 800))
          defer: stream.close()
          armSend(fault.cint)
          defer: armSend(0)
          let pending = stream.shutdown()
          stream.close()
          check stream.shutdown() == pending
          case fault
          of oneByte:
            waitFor pending
            check sendCalls() > 1
            check sentExactlyOnce() == 1
          of blocked:
            expect MailTimeoutError: waitFor pending
            check sendCalls() > 0
          of writeError:
            expect OSError: waitFor pending
            check sendCalls() == 1
          of disabled, brokenPipe: discard
          check not stream.isOpen
          check pending.finished

    test "dispatcher resumes after session expiry without sending":
      withServer(opening & @[pauseMs(400)], port):
        let stream = readyStream(port, MailLimits(sessionTimeoutMs: 250))
        armSend(oneByte.cint)
        defer: armSend(0)
        let pending = stream.shutdown()
        sleep(300)
        expect MailTimeoutError: waitFor pending
        check sendCalls() == 0

    for expired in [false, true]:
      let after = expired
      test "start shutdown after deadline = " & $after:
        let ending = if after: pauseMs(450) else: expectTlsShutdown()
        withServer(opening & @[ending], port):
          let stream = readyStream(port, MailLimits(sessionTimeoutMs: 350))
          sleep(if after: 370 else: 220)
          armSend(oneByte.cint)
          defer: armSend(0)
          if after:
            expect MailTimeoutError: waitFor stream.shutdown()
            check sendCalls() == 0
          else:
            waitFor stream.shutdown()
            check sentExactlyOnce() == 1

    test "blocked shutdown isolates concurrent IO and releases its descriptor":
      let baseline = activeDescriptors()
      withServer([expectCommand("PING"), reply("pong\r\n"),
                  expectCommand("NEW"), reply("fresh\r\n")], otherPort):
        let other = newMailStream(MailLimits(sessionTimeoutMs: 1000), Loopback)
        defer: other.close()
        waitFor other.open(Loopback, otherPort, false, "")
        withServer(opening & @[pauseMs(500)], port):
          let stream = readyStream(port, MailLimits(sessionTimeoutMs: 300))
          armSend(blocked.cint)
          defer: armSend(0)
          let pending = stream.shutdown()
          waitFor sleepAsync(5)
          require sendCalls() > 0
          stream.close()
          waitFor other.send("PING\r\n")
          check waitFor(other.readLine()) == "pong"
          check not pending.finished
          expect MailTimeoutError: waitFor pending
          let attempts = sendCalls()
          let replacement = newAsyncSocket()
          defer: replacement.close()
          check replacement.getFd().cint == sendTarget()
          waitFor sleepAsync(30)
          waitFor other.send("NEW\r\n")
          check waitFor(other.readLine()) == "fresh"
          check sendCalls() == attempts
          check stream.shutdown() == pending
      check activeDescriptors() == baseline
