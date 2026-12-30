## Run with nim c -r --outdir:build examples/local_smtp.nim
import nim_mail/smtp
import ../tests/local_server

withServer([reply("220 mail.example ready\r\n"),
            expectCommand("EHLO client.example"),
            reply("250-mail.example\r\n250-SIZE 2048\r\n250 8BITMIME\r\n"),
            expectCommand("QUIT"), reply("221 2.0.0 bye\r\n")], port):
  let client = newSmtpClient(Loopback, port)
  defer: client.close()
  let greeting = client.connect()
  echo "Greeting: ", greeting.code
  if greeting.code == 220:
    let response = client.ehlo("client.example")
    if response.code == 250:
      for extension in client.capabilities:
        echo extension
    let goodbye = client.quit()
    echo "QUIT: ", goodbye.code, " ", goodbye.enhancedCode
