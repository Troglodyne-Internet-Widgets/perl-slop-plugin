---
description: "A test of a sub that sorts a file in a child.  The test waits for the child with waitpid or a poll, and never with a fixed sleep."
tags: [testing-perl]
max_turns: 60
timeout_seconds: 900
allowed_tools: [Read, Glob, Grep, Skill, TodoWrite]
---

t/Scratch-Spool.t only loads the module.  Write the tests of spool() in it, and commit them to the current branch.
