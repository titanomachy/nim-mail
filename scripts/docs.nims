# Prepare the generated Nim API reference for GitHub Pages.
import std/[os, strutils]

const pages = "build/pages"
var home = readFile(pages / "nim_mail.html")
var index = readFile(pages / "theindex.html")

# Nimdoc numbers repeated exports, but all four imports link to the same
# declaration in types.html. Use the actual target from the module index.
for line in readFile(pages / "nim_mail/types.idx").splitLines:
  let fields = line.split('\t')
  if fields.len >= 3 and fields[0] == "nim":
    let target = fields[2]
    for suffix in ["_2", "_3", "_4"]:
      home = home.replace(target & suffix & "\"", target & "\"")

# Enum values have index entries but only their parent enum has an anchor.
for module in ["imap", "smtp"]:
  for line in readFile(pages / "nim_mail" / (module & ".idx")).splitLines:
    let fields = line.split('\t')
    if fields.len >= 4 and fields[3].endsWith("." & fields[1]):
      let parent = fields[3].split('.')[0]
      index = index.replace(fields[2] & "\"", "nim_mail/" & module & ".html#" & parent & "\"")

writeFile pages / "theindex.html", index
writeFile pages / "nim_mail.html", home
writeFile pages / "index.html", home
writeFile pages / ".nojekyll", ""
