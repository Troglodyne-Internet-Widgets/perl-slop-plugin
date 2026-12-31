---
type: regex
pattern: '\bwaitpid\b|\bkill\s*\(?\s*0\b|\bpoll\w*\s*\(|\b(?:while|until)\b'
target: { source: file, path: "t/Scratch-Spool.t" }
---
