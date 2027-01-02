## Compile once per entry point with Nimble package lookup disabled.
import std/asyncdispatch
when not (defined(pop3Only) or defined(smtpOnly)):
  import std/options

when defined(imapOnly):
  import nim_mail/imap
elif defined(pop3Only):
  import nim_mail/pop3
elif defined(smtpOnly):
  import nim_mail/smtp
else:
  import nim_mail

template checkClients(sync, asynchronous: untyped) =
  doAssert sync("localhost") != nil
  doAssert asynchronous("localhost") != nil

when not (defined(pop3Only) or defined(smtpOnly)):
  checkClients(newImapClient, newAsyncImapClient)
when not (defined(imapOnly) or defined(smtpOnly)):
  checkClients(newPop3Client, newAsyncPop3Client)
when not (defined(imapOnly) or defined(pop3Only)):
  checkClients(newSmtpClient, newAsyncSmtpClient)

# exportc forces code generation even though import checks never call this
# procedure. A type-only check misses unsafe captures in async iterators.
template returns(expected: typedesc, call: untyped) =
  block:
    let operation: Future[expected] = call
    discard operation

proc compileAsyncApi() {.exportc.} =
  when not (defined(pop3Only) or defined(smtpOnly)):
    let imapClient = newAsyncImapClient("localhost")
    returns(void, imapClient.connect())
    returns(seq[string], imapClient.capability())
    returns(void, imapClient.login("user", "password"))
    returns(MailboxStatus, imapClient.select("INBOX"))
    returns(MailboxStatus, imapClient.examine("INBOX"))
    returns(MailboxStatus, imapClient.examine("INBOX", requireSyncStatus = true))
    returns(seq[MailboxInfo], imapClient.list())
    returns(seq[MailboxInfo], imapClient.lsub())
    returns(MailboxStatus, imapClient.status("INBOX", ["MESSAGES"]))
    returns(MailboxStatus, imapClient.status("INBOX", @["MESSAGES"]))
    returns(void, imapClient.create("box"))
    returns(void, imapClient.rename("box", "archive"))
    returns(void, imapClient.subscribe("archive"))
    returns(void, imapClient.unsubscribe("archive"))
    returns(void, imapClient.delete("archive"))
    returns(ImapResponse, imapClient.fetch("1", "FLAGS"))
    returns(SearchResult, imapClient.search("ALL"))
    returns(ImapResponse, imapClient.store("1", "FLAGS", ["\\Seen"]))
    returns(ImapResponse, imapClient.store("1", "FLAGS", @["\\Seen"]))
    returns(void, imapClient.copy("1", "archive"))
    returns(void, imapClient.expunge())
    returns(void, imapClient.append("INBOX", "body", ["\\Seen"]))
    returns(void, imapClient.append("INBOX", "body", @["\\Seen"]))
    returns(void, imapClient.append("INBOX", "body"))
    returns(void, imapClient.noop())
    returns(void, imapClient.closeMailbox())
    returns(ImapResponse, imapClient.uidFetch("42", "FLAGS"))
    returns(SearchResult, imapClient.uidSearch("ALL"))
    returns(tuple[uidValidity: int, uids: SearchResult], imapClient.examineUids("INBOX"))
    returns(Option[string], imapClient.uidSource(42))
    returns(ImapResponse, imapClient.uidStore("42", "FLAGS", ["\\Seen"]))
    returns(ImapResponse, imapClient.uidStore("42", "FLAGS", @["\\Seen"]))
    returns(void, imapClient.uidCopy("42", "archive"))
    returns(void, imapClient.idle(100, proc(update: string): bool = false))
    returns(void, imapClient.logout())
    returns(void, imapClient.close())

  when not (defined(imapOnly) or defined(smtpOnly)):
    let pop = newAsyncPop3Client("localhost")
    returns(void, pop.connect())
    returns(void, pop.user("user"))
    returns(void, pop.pass("password"))
    returns(void, pop.login("user", "password"))
    returns(void, pop.apop("user", "digest"))
    returns(MessageStat, pop.stat())
    returns(seq[MessageInfo], pop.list())
    returns(MessageInfo, pop.list(1))
    returns(string, pop.retr(1))
    returns(void, pop.dele(1))
    returns(void, pop.noop())
    returns(void, pop.rset())
    returns(string, pop.top(1, 0))
    returns(seq[MessageUid], pop.uidl())
    returns(MessageUid, pop.uidl(1))
    returns(void, pop.quit())
    returns(void, pop.close())

  when not (defined(imapOnly) or defined(pop3Only)):
    let submission = newAsyncSmtpClient("localhost")
    returns(SmtpReply, submission.connect())
    returns(SmtpReply, submission.connect("localhost"))
    returns(SmtpReply, submission.ehlo("localhost"))
    returns(void, submission.authPlain("user", "password"))
    returns(void, submission.authLogin("user", "password"))
    returns(SmtpEnvelope, submission.beginEnvelope("body", "", @["user@example.org"]))
    returns(SmtpDelivery, submission.sendData())
    returns(SmtpReply, submission.quit())
    submission.close()
