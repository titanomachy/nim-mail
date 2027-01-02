## Run with nim c -r --outdir:build examples/local_envelope.nim
import std/options
import nim_mail/smtp
import ../tests/local_server

const message = "\nMeeting at the café.\n\n."

let limits = MailLimits(sessionTimeoutMs: 8_000)

proc demonstrate(finalReply: Step) =
  withServer([reply("220 ready\r\n"), expectCommand("EHLO client.example"),
              reply("250-host\r\n250 8BITMIME\r\n"),
              expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
              expectCommand("RCPT TO:<draft@example.org>"), reply("250 ok\r\n"),
              expectCommand("RSET"), reply("250 reset\r\n"),
              expectCommand("MAIL FROM:<> BODY=8BITMIME"),
              reply("250 sender ok\r\n"),
              expectCommand("RCPT TO:<ada@example.org>"), reply("250 2.1.5 ok\r\n"),
              expectCommand("RCPT TO:<bob@example.org>"), reply("450 4.2.0 busy\r\n"),
              expectCommand("RCPT TO:<sam@example.org>"), reply("550 5.1.1 unknown\r\n"),
              expectCommand("DATA"), reply("354 proceed\r\n"),
              expectData("\r\nMeeting at the café.\r\n\r\n.\r\n"),
              finalReply,
              expectCommand("QUIT"), reply("221 bye\r\n")], port):
    let client = newSmtpClient(Loopback, port, limits = limits)
    defer: client.close()
    if client.connect().code == 220 and client.ehlo("client.example").code == 250:
      discard client.beginEnvelope("draft", "", @["draft@example.org"])
      try:
        discard client.beginEnvelope(message, "", @["invalid address"])
      except ValueError:
        # The draft can no longer be sent. A valid replacement triggers RSET.
        echo "Correcting the recipient before submission."
      # The leading blank line puts café in the body. Only 8BITMIME is needed.
      let envelope = client.beginEnvelope(message, returnPath = "",
        recipients = @["ada@example.org", "bob@example.org", "sam@example.org"])
      echo "MAIL FROM: ", envelope.senderReply.code
      for recipient in envelope.recipients:
        echo recipient.address, " ", recipient.reply.enhancedCode, " ", recipient.status
      if envelope.pending.isSome:
        let delivery = client.sendData()
        for entry in delivery.recipients:
          echo entry.recipient.address, " ", entry.outcome
          if entry.outcome == deliveryUncertain:
            echo "Check server acceptance before retrying."
        if delivery.reply.isNone: return
      discard client.quit()

demonstrate(reply("250 2.0.0 queued\r\n"))
# A separate attempt loses its acknowledgment after the server reads DATA.
demonstrate(dropConnection())
