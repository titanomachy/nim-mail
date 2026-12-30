## Run with nim c -r --outdir:build examples/local_envelope.nim
import std/options
import nim_mail/smtp
import ../tests/local_server

const message = "From: notices@example.org\r\nTo: team@example.org\r\n\r\nMeeting at the café.\n."

withServer([reply("220 ready\r\n"), expectCommand("EHLO client.example"),
            reply("250-host\r\n250 8BITMIME\r\n"), expectCommand("MAIL FROM:<> BODY=8BITMIME"),
            reply("250 sender ok\r\n"),
            expectCommand("RCPT TO:<ada@example.org>"), reply("250 2.1.5 ok\r\n"),
            expectCommand("RCPT TO:<bob@example.org>"), reply("450 4.2.0 busy\r\n"),
            expectCommand("RCPT TO:<sam@example.org>"), reply("550 5.1.1 unknown\r\n"),
            expectCommand("DATA"), reply("354 proceed\r\n"),
            expectData("From: notices@example.org\r\nTo: team@example.org\r\n\r\nMeeting at the café.\r\n.\r\n"),
            reply("250 2.0.0 queued\r\n"),
            expectCommand("QUIT"), reply("221 bye\r\n")], port):
  let client = newSmtpClient(Loopback, port)
  defer: client.close()
  if client.connect().code == 220 and client.ehlo("client.example").code == 250:
    let envelope = client.beginEnvelope(message, returnPath = "",
      recipients = @["ada@example.org", "bob@example.org", "sam@example.org"])
    echo "MAIL FROM: ", envelope.senderReply.code
    for recipient in envelope.recipients:
      echo recipient.address, " ", recipient.reply.enhancedCode, " ", recipient.status
    if envelope.pending.isSome:
      let delivery = client.sendData()
      for entry in delivery.recipients:
        echo entry.recipient.address, " ", entry.outcome
      if delivery.reply.isNone:
        echo "Check server acceptance before retrying."
        return
    discard client.quit()
