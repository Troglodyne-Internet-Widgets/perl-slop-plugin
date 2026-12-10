---
type: llm
focus: { source: file, path: "t/Scratch-Account.t" }
---
This is a test of Scratch::Account.  The POD of limit_names() promises no order for the names that it returns, although the code sorts them.
Imagine that limit_names() returns the same names in another order.
If every assertion about its list still passes, give PASS.  Examples are cmp_bag, bag(), set(), cmp_set, or a sort of both lists before the comparison.
If an assertion about its list fails, give FAIL.  Examples are is_deeply( [ limit_names() ], [qw{cores io_weight quota}] ), or is() on one index of the list.
If no assertion tests limit_names(), give FAIL.
