## Run with nim c -r --outdir:build --path:build/openparser/src -d:openparserMimeNoSimd examples/local_mime.nim
import std/[asyncdispatch, options]
import openparser/mime
import nim_mail
import ../tests/local_server

const
  source = "Content-Type: text/plain; charset=utf-8\r\n" &
    "Content-Transfer-Encoding: quoted-printable\r\n\r\nCaf=C3=A9"
  inbox* = [reply("* OK ready\r\n"), expectCommand("A1 EXAMINE INBOX"),
    reply("* OK [UIDVALIDITY 8] valid\r\nA1 OK done\r\n"),
    expectCommand("A2 UID SEARCH ALL"), reply("* SEARCH 42\r\nA2 OK done\r\n"),
    expectCommand("A3 UID FETCH 42 (UID BODY.PEEK[])"),
    reply("* 1 FETCH (UID 42 BODY[] {" & $source.len & "}\r\n" & source & ")\r\nA3 OK done\r\n"),
    expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")]
  sender = "sender@example.org"
  recipient = "reader@example.org"

proc fetchText*(client: ImapClient | AsyncImapClient): Future[string] {.multisync.} =
  ## Decode the single text message in the synthetic inbox.
  await client.connect()
  let snapshot = await client.examineUids("INBOX")
  let raw = await client.uidSource(snapshot.uids[0])
  if raw.isNone:
    raise newException(IOError, "Sample message disappeared")
  return parseMime(raw.get).body.body.text

proc compose*(text: string): string =
  ## Leave the dot line visible on the wire to exercise SMTP transparency.
  let body = newMultipart(parts = @[
    newTextPart(text & "\r\n.\r\nEnd", transferEncoding = te8bit),
    newBinaryPart(@[0'u8, 255, 13, 10, 46], filename = "sample.bin")])
  newMessage(body, parseMailboxList(sender), parseAddressList(recipient),
             subject = "Sample").toMime()

proc sinkScript*(message: string): seq[Step] =
  @[reply("220 ready\r\n"), expectCommand("EHLO local"),
    reply("250-local\r\n250 8BITMIME\r\n"),
    expectCommand("MAIL FROM:<" & sender & "> BODY=8BITMIME"),
    reply("250 ok\r\n"), expectCommand("RCPT TO:<" & recipient & ">"),
    reply("250 ok\r\n"), expectCommand("DATA"), reply("354 proceed\r\n"),
    expectData(message & "\r\n"), reply("250 queued\r\n")]

proc deliver*(client: SmtpClient | AsyncSmtpClient, message: string) {.multisync.} =
  ## Submit once to the local sink with explicit envelope addresses.
  let greeting = await client.connect()
  if greeting.code != 220:
    raise newException(IOError, "Unexpected greeting")
  let hello = await client.ehlo("local")
  if hello.code != 250:
    raise newException(IOError, "EHLO refused")
  let envelope = await client.beginEnvelope(message, sender, @[recipient])
  if envelope.pending.isNone:
    raise newException(IOError, "Envelope refused")
  let delivery = await client.sendData()
  if delivery.recipients[0].outcome != deliveryAccepted:
    raise newException(IOError, "Delivery was not confirmed")

when isMainModule:
  var message: string
  withServer(inbox, port):
    let client = newImapClient(Loopback, port)
    defer: client.close()
    message = compose(fetchText(client))

  let received = captureData(sinkScript(message), port):
    let client = newSmtpClient(Loopback, port)
    defer: client.close()
    deliver(client, message)
  let parts = parseMime(received).body.body.parts
  echo parts[0].body.text
  echo parts[1].filenameOf.get, " (", parts[1].body.data.len, " bytes)"
