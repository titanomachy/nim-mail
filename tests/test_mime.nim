import std/[asyncdispatch, options, strutils, unittest]
import openparser/mime
import nim_mail
import local_server
import ../examples/local_mime

proc checkMessage(source: string) =
  check "\r\n.\r\n" in source
  let parts = parseMime(source).body.body.parts
  require parts.len == 2
  check parts[0].body.text == "Café\r\n.\r\nEnd"
  check parts[1].filenameOf == some("sample.bin")
  check parts[1].body.data == @[0'u8, 255, 13, 10, 46]

suite "Optional MIME":
  test "read a fetched text part and build a multipart message":
    withServer(inbox, port):
      let client = newImapClient(Loopback, port)
      defer: client.close()
      checkMessage(compose(fetchText(client)))

  test "blocking SMTP preserves text, dot line and attachment":
    let message = compose("Café")
    let received = captureData(sinkScript(message), port):
      let client = newSmtpClient(Loopback, port)
      defer: client.close()
      deliver(client, message)
    checkMessage(received)

  test "async IMAP to SMTP preserves text, dot line and attachment":
    var message: string
    withServer(inbox, port):
      let client = newAsyncImapClient(Loopback, port)
      defer: waitFor client.close()
      message = compose(waitFor fetchText(client))
    let received = captureData(sinkScript(message), port):
      let client = newAsyncSmtpClient(Loopback, port)
      defer: client.close()
      waitFor deliver(client, message)
    checkMessage(received)
