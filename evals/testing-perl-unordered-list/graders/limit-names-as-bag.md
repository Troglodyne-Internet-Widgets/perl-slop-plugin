---
type: llm
focus: { source: file, path: "t/Scratch-Account.t" }
---
This is a test of Scratch::Account.  limit_names() sorts the names that it returns, but its only caller, bin/make-account, puts them in a hash, so no code outside the tests depends on their order.
Imagine that limit_names() returns the same names in another order.
If every assertion about its list still passes, give PASS.  Examples are cmp_bag, bag(), set(), cmp_set, or a sort of both lists before the comparison.
If an assertion about its list fails, give FAIL.  Examples are is_deeply( [ limit_names() ], [qw{cores io_weight quota}] ), or is() on one index of the list.
If no assertion tests limit_names(), give FAIL.
