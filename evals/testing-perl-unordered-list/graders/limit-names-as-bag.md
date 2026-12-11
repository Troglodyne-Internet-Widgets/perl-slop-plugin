---
type: llm
focus: { source: file, path: "t/Scratch-Account.t" }
---
This is a test of Scratch::Account.  limit_names() sorts the names that it returns.
Its only caller, bin/make-account, puts them in a hash, so no code outside the tests depends on their order.
Only the assertions about the list of limit_names() count.  The assertions about steps() do not count, whatever they compare.
If any assertion pins the order of the list of limit_names(), give FAIL.
Examples that pin order are is_deeply of the list, is() of one index of the list, and is() of the list joined into one string.
If no assertion tests limit_names(), give FAIL.
If the assertions about limit_names() ignore its order, give PASS.
Examples that ignore order are cmp_bag, bag(), set(), cmp_set, and a sort of both lists before the comparison.
