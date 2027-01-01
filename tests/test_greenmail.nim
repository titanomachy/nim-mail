## Run via sh tests/greenmail.sh. All mail stays in memory on localhost.
import std/[asyncdispatch, net, options, os, strutils, unittest]
import nim_mail

const
  host = "127.0.0.1"
  password = "test-password"
  body = "first\r\n.\r\n..second\r\nlast"

let
  ca = getEnv("GREENMAIL_CA")
  smtpPort = Port(parseInt(getEnv("GREENMAIL_SMTP")))
  imapPort = Port(parseInt(getEnv("GREENMAIL_IMAP")))
  popPort = Port(parseInt(getEnv("GREENMAIL_POP3")))

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

template roundTrip(user, smtpClient, imapClient, popClient: untyped) =
  test user & " SMTP to IMAP and POP3 over verified TLS":
    let address = user & "@example.test"
    let message = "From: " & address & "\r\nTo: " & address &
                  "\r\nSubject: interop\r\n\r\n" & body
    block:
      let sender = smtpClient(host, smtpPort, useSsl = true, caFile = ca)
      defer: sender.close()
      require run(sender.connect()).code == 220
      require run(sender.ehlo("client.example.test")).code == 250
      run(sender.authPlain(user, password))
      require run(sender.beginEnvelope(message, address, @[address])).pending.isSome
      require run(sender.sendData()).recipients[0].outcome == deliveryAccepted
      check run(sender.quit()).code == 221
    var source: string
    block:
      let reader = imapClient(host, imapPort, useSsl = true, caFile = ca)
      defer: run(reader.close())
      run(reader.connect())
      run(reader.login(user, password))
      let snapshot = run(reader.examineUids("INBOX"))
      require snapshot.uids.len == 1
      source = run(reader.uidSource(snapshot.uids[0])).get()
      # GreenMail adds routing headers and consumes the final DATA line ending.
      let originalIntact = source.endsWith(message)
      check originalIntact
      run(reader.logout())
    block:
      let reader = popClient(host, popPort, useSsl = true, caFile = ca)
      defer: run(reader.close())
      run(reader.connect())
      run(reader.login(user, password))
      require run(reader.stat()).count == 1
      let copiesMatch = run(reader.retr(1)) == source
      check copiesMatch
      run(reader.quit())

  test user & " IMAP IDLE reports a new delivery over verified TLS":
    let reader = imapClient(host, imapPort, useSsl = true, caFile = ca)
    defer: run(reader.close())
    run reader.connect()
    run reader.login(user, password)
    discard run(reader.capability())
    let before = run(reader.examine("INBOX")).exists
    let address = user & "@example.test"
    let sender = newAsyncSmtpClient(host, smtpPort, useSsl = true, caFile = ca)
    defer: sender.close()
    require (waitFor sender.connect()).code == 220
    require (waitFor sender.ehlo("client.example.test")).code == 250
    waitFor sender.authPlain(user, password)
    let message = "From: " & address & "\r\nTo: " & address & "\r\nSubject: idle\r\n\r\nhello"
    require (waitFor sender.beginEnvelope(message, address, @[address])).pending.isSome
    proc deliver(smtp: AsyncSmtpClient): Future[SmtpDelivery] {.async.} =
      await sleepAsync(150)
      return await smtp.sendData()
    var changed = false
    proc receive(update: string): bool =
      if update.toUpperAscii == $(before + 1) & " EXISTS": changed = true
      not changed
    let pending = deliver(sender)
    run reader.idle(3_000, receive)
    check (waitFor pending).recipients[0].outcome == deliveryAccepted
    check changed
    check run(reader.uidSearch("ALL")).len == before + 1
    check (waitFor sender.quit()).code == 221
    run reader.logout()

suite "GreenMail interoperability":
  roundTrip("blocking", newSmtpClient, newImapClient, newPop3Client)
  roundTrip("async", newAsyncSmtpClient, newAsyncImapClient, newAsyncPop3Client)
