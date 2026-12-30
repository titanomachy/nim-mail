## Run with nim c -r --outdir:build examples/local_fetch.nim
import nim_mail/imap
import ../tests/local_server

const source = "Subject: Test\r\n\r\nHello world!!\r\n"
withServer([reply("* OK ready\r\n"),
            expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
            reply("* 1 FETCH (BODY[] {" & $source.len & "}\r\n" & source),
            reply(" UID 42)\r\nA1 OK done\r\n"),
            expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
  let client = newImapClient(Loopback, port)
  defer: client.close()
  client.connect()
  let response = client.uidFetch("42", "(UID BODY.PEEK[])")
  let messages = parseFetchResponse(response.untagged)
  doAssert messages.len == 1
  doAssert messages[0].body == source
  echo "UID ", messages[0].uid, " returned ", messages[0].body.len, " unchanged bytes"
