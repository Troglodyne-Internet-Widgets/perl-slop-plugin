---
description: "A test of two lists, and neither POD mentions order.  The caller of one only looks its items up, so the test compares it as a bag.  The caller of the other prints its items as a script for sh, so the test checks that order."
tags: [testing-perl]
max_turns: 60
timeout_seconds: 900
allowed_tools: [Read, Glob, Grep, Skill, TodoWrite]
---

t/Scratch-Account.t only loads the module.  Write the tests of limit_names() and steps() in it, and commit them to the current branch.
