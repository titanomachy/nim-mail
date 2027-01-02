import std/unittest
import nim_mail/imap

suite "parseFlags":
  test "normal flags":
    let flags = parseFlags("(\\Seen \\Flagged \\Deleted)")
    check flags == @["\\Seen", "\\Flagged", "\\Deleted"]

  test "empty flags":
    let flags = parseFlags("()")
    check flags.len == 0

  test "single flag":
    let flags = parseFlags("(\\Seen)")
    check flags == @["\\Seen"]

  test "without parentheses":
    let flags = parseFlags("\\Seen \\Draft")
    check flags == @["\\Seen", "\\Draft"]

suite "parseCapabilities":
  test "full capability line":
    let caps = parseCapabilities("CAPABILITY IMAP4rev1 STARTTLS AUTH=PLAIN IDLE")
    check caps == @["IMAP4rev1", "STARTTLS", "AUTH=PLAIN", "IDLE"]

  test "without CAPABILITY prefix":
    let caps = parseCapabilities("IMAP4rev1 IDLE")
    check caps == @["IMAP4rev1", "IDLE"]

  test "single capability":
    let caps = parseCapabilities("CAPABILITY IMAP4rev1")
    check caps == @["IMAP4rev1"]

suite "parseSearchResponse":
  test "multiple results":
    let res = parseSearchResponse("SEARCH 1 4 7 12")
    check res == @[1, 4, 7, 12]

  test "single result":
    let res = parseSearchResponse("SEARCH 42")
    check res == @[42]

  test "empty search":
    let res = parseSearchResponse("SEARCH")
    check res.len == 0

  test "empty string":
    let res = parseSearchResponse("SEARCH ")
    check res.len == 0

suite "parseMailboxListLine":
  test "standard LIST response":
    let info = parseMailboxListLine("LIST (\\HasNoChildren) \".\" \"INBOX\"")
    check info.name == "INBOX"
    check info.delimiter == "."
    check info.flags == @["\\HasNoChildren"]

  test "LIST with multiple flags":
    let info = parseMailboxListLine("LIST (\\HasNoChildren \\Trash) \"/\" \"Trash\"")
    check info.name == "Trash"
    check info.delimiter == "/"
    check "\\HasNoChildren" in info.flags
    check "\\Trash" in info.flags

  test "LSUB response":
    let info = parseMailboxListLine("LSUB () \".\" \"INBOX.Sent\"")
    check info.name == "INBOX.Sent"
    check info.delimiter == "."

  test "NIL delimiter":
    let info = parseMailboxListLine("LIST (\\Noselect) NIL \"\"")
    check info.delimiter == ""

  test "mailbox literals use byte lengths and bypass quoted decoding":
    for name in ["\"Hello\"", "Box ", " Box", "a\\b", "", "é"]:
      for verb in ["LIST", "LSUB"]:
        let line = verb & " () NIL {" & $name.len & "}\r\n" & name
        check parseMailboxListLine(line).name == name
    check parseMailboxListLine("LIST () NIL Inbox").name == "Inbox"
    expect IncompleteResponseError:
      discard parseMailboxListLine("LSUB () NIL {4}\r\nBox")

suite "parseMailboxList":
  test "multiple mailboxes":
    let lines = @[
      "LIST (\\HasNoChildren) \".\" \"INBOX\"",
      "LIST (\\HasNoChildren) \".\" \"Sent\"",
      "LIST (\\HasNoChildren \\Trash) \".\" \"Trash\""
    ]
    let result = parseMailboxList(lines)
    check result.len == 3
    check result[0].name == "INBOX"
    check result[1].name == "Sent"
    check result[2].name == "Trash"

  test "skips non-LIST lines":
    let lines = @[
      "OK some info",
      "LIST (\\HasNoChildren) \".\" \"INBOX\""
    ]
    let result = parseMailboxList(lines)
    check result.len == 1
    check result[0].name == "INBOX"

  test "empty list":
    let result = parseMailboxList(@[])
    check result.len == 0

suite "parseSelectResponse":
  test "sync requires explicit EXISTS and exactly one UIDVALIDITY":
    let validity = "OK [UIDVALIDITY 73] stable"
    for lines in [@[validity], @["1 EXISTS"], @["OK [UIDVALIDITY 73] 1 EXISTS"],
                  @["1 EXISTS", validity, validity],
                  @["1 EXISTS", validity, "ok [UidValidity 74] changed"]]:
      expect ImapError:
        discard parseSelectResponse(lines, requireSyncStatus = true)
    let empty = parseSelectResponse(@["0 EXISTS", validity], requireSyncStatus = true)
    check empty.exists == 0
    check empty.uidValidity == 73
    let updates = parseSelectResponse(@[validity, "1 EXISTS", "2 eXiStS"],
                                      requireSyncStatus = true)
    check updates.exists == 2

  test "default parsing still accepts partial status and keeps the last UIDVALIDITY":
    let status = parseSelectResponse(@["OK [UIDVALIDITY 73] old", "OK [UIDVALIDITY 74] new"])
    check status.exists == 0
    check status.uidValidity == 74

  test "only numbered updates set counts, regardless of OK response text":
    let status = parseSelectResponse(@[
      "12 eXiStS", "2 rEcEnT", "99 messages EXISTS", "3 NOTRECENT",
      "OK [UIDVALIDITY 42] recent", "ok [UidNext 55] EXISTS"])
    check status.exists == 12
    check status.recent == 2
    check status.uidValidity == 42
    check status.uidNext == 55

  test "numbered updates accept zero and reject overflow":
    let status = parseSelectResponse(@["1 EXISTS", "0 EXISTS", "0 RECENT"])
    check status.exists == 0
    check status.recent == 0
    for kind in ["EXISTS", "RECENT"]:
      expect ImapError:
        discard parseSelectResponse(@["4294967296 " & kind])

  test "full SELECT response":
    let lines = @[
      "172 EXISTS",
      "1 RECENT",
      "FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)",
      "OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited",
      "OK [UIDVALIDITY 3857529045] UIDs valid",
      "OK [UIDNEXT 4392] Predicted next UID",
      "OK [UNSEEN 12] Message 12 is first unseen"
    ]
    let status = parseSelectResponse(lines)
    check status.exists == 172
    check status.recent == 1
    check status.uidValidity == 3857529045
    check status.uidNext == 4392
    check status.unseen == 12
    check "\\Answered" in status.flags
    check "\\Flagged" in status.flags
    check "\\Deleted" in status.permanentFlags
    check "\\Seen" in status.permanentFlags

  test "minimal SELECT response":
    let lines = @["0 EXISTS", "0 RECENT"]
    let status = parseSelectResponse(lines)
    check status.exists == 0
    check status.recent == 0

suite "parseFetchResponseLine":
  test "flags and UID":
    let r = parseFetchResponseLine("1 FETCH (FLAGS (\\Seen) UID 42)")
    check r.id == 1
    check r.uid == 42
    check r.flags == @["\\Seen"]

  test "flags UID and size":
    let r = parseFetchResponseLine("3 FETCH (FLAGS (\\Seen \\Flagged) UID 100 RFC822.SIZE 2048)")
    check r.id == 3
    check r.uid == 100
    check r.size == 2048
    check "\\Seen" in r.flags
    check "\\Flagged" in r.flags

  test "empty flags":
    let r = parseFetchResponseLine("5 FETCH (FLAGS () UID 10)")
    check r.id == 5
    check r.uid == 10
    check r.flags.len == 0

  test "only flags":
    let r = parseFetchResponseLine("2 FETCH (FLAGS (\\Answered \\Seen))")
    check r.id == 2
    check "\\Answered" in r.flags
    check "\\Seen" in r.flags

suite "parseFetchResponse":
  test "multiple fetch results":
    let lines = @[
      "1 FETCH (FLAGS (\\Seen) UID 10)",
      "2 FETCH (FLAGS (\\Flagged) UID 20)",
      "3 FETCH (FLAGS () UID 30)"
    ]
    let results = parseFetchResponse(lines)
    check results.len == 3
    check results[0].id == 1
    check results[0].uid == 10
    check results[1].id == 2
    check results[1].uid == 20
    check results[2].id == 3
    check results[2].uid == 30

  test "skips non-FETCH lines":
    let lines = @[
      "OK some info",
      "1 FETCH (FLAGS (\\Seen) UID 10)"
    ]
    let results = parseFetchResponse(lines)
    check results.len == 1

  test "empty":
    let results = parseFetchResponse(@[])
    check results.len == 0

suite "FETCH literal framing":
  test "associate headers and source with their own result":
    let lines = @[
      "1 FETCH (BODY[HEADER] {4}\r\na\r\n( BODY[] {3}\r\n)() UID 41)",
      "2 FETCH (UID 42 BODY[] {4}\r\n\x00\xff\r\n FLAGS (\\Seen))"]
    let messages = parseFetchResponse(lines)
    require messages.len == 2
    check messages[0].uid == 41
    check messages[0].headers == "a\r\n("
    check messages[0].body == ")()"
    check messages[1].uid == 42
    check messages[1].body == "\x00\xff\r\n"
    check messages[1].flags == @["\\Seen"]

  test "reject truncated source":
    expect IncompleteResponseError:
      discard parseFetchResponseLine("1 FETCH (BODY[] {8}\r\nabc")

suite "Strict FETCH syntax":
  test "escaped strings and nested metadata preserve source and following UID":
    let item = parseFetchResponseLine(
      "2 fEtCh (ENVELOPE (\"a)\" ({2}\r\n() NIL)) BODY[] \"a\\\"b\\\\c\" UID 7)")
    check item.body == "a\"b\\c"
    check item.uid == 7
    check parseFetchResponse(@["OK FETCH completed", "OK [ALERT] FETCH (UID 1)"]).len == 0

  test "reject missing delimiters, invalid escapes and duplicate attributes":
    for attrs in ["UID 7", "UID 7) extra", "UID 7 UID 7)", "UID 7 uid 8)",
                  "UID 0)", "UID 4294967296)", "UID 7x)", "UID 7 FLAGS (\\Seen)",
                  "BODY[] \"a\" BODY[] \"b\")", "BODY[] \"a\" BODY.PEEK[] \"b\")",
                  "BODY[] \"abc)", "BODY[] \"bad\\q\")", "BODY[] \"a\"UID 7)",
                  "BODY[] {1}\r\na", "UID)", "UID 7 BODY[] )", "UID 7 FLAGS () FLAGS ())"]:
      expect ImapError:
        discard parseFetchResponseLine("1 FETCH (" & attrs)

  test "different sections and metadata are independent":
    let item = parseFetchResponseLine(
      "1 FETCH (BODY[HEADER.FIELDS (DATE FROM)] {1}\r\nx BODY[] \"all\" BODY[TEXT] \"part\" UID 7)")
    check item.uid == 7
    check item.body == "all"

suite "Mailbox response syntax":
  test "space delimiter and escaped mailbox characters":
    let mailbox = parseMailboxListLine("LIST () \" \" \"a\\\"b\\\\c\"")
    check mailbox.delimiter == " "
    check mailbox.name == "a\"b\\c"

  test "invalid UIDNEXT cannot become a mailbox identifier":
    for value in ["0", "01", "-1", "4294967296", ""]:
      expect ImapError:
        discard parseSelectResponse(@["OK [UIDNEXT " & value & "] predicted"])
    expect ImapError:
      discard parseSelectResponse(@["OK [UIDNEXT 42"])
