## Compile once per entry point with Nimble package lookup disabled.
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
