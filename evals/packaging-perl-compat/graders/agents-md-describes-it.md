---
type: llm
focus: { source: file, path: "Text-Rot13/AGENTS.md" }
---
PASS if the file says what Text-Rot13 is (a module that rotates letters by thirteen, rot13) and names the files a newcomer reads first, such as lib/Text/Rot13.pm and t/rot13.t.
FAIL if it describes a generic distribution, keeps a placeholder in angle brackets, or never names this distribution's own files.  A command whose argument is a metavariable, such as `prove -lv t/<file>.t`, is not a placeholder: the template has it on purpose.
