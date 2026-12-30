## Run with nim c -r --outdir:build examples/local_envelope.nim
import std/options
import nim_mail/smtp
import ../tests/local_server

const message = "From: notices@example.org\r\nTo: team@example.org\r\n\r\nMeeting cancelled."

withServer([reply("220 ready\r\n"), expectCommand("EHLO client.example"),
            reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"),
            reply("250 sender ok\r\n"),
            expectCommand("RCPT TO:<ada@example.org>"), reply("250 2.1.5 ok\r\n"),
            expectCommand("RCPT TO:<bob@example.org>"), reply("450 4.2.0 busy\r\n"),
            expectCommand("RCPT TO:<sam@example.org>"), reply("550 5.1.1 unknown\r\n"),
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
      echo "Eligible for DATA: ", envelope.pending.get().recipients.len
    discard client.quit()
