# B-101: vendor advisory findings carry the advisory's rating

## Problem

An advisory finding for a pinned artifact says "N advisory(ies) (worst:
critical)" and is severity `info`. It ranks below every warning, so a critical
unpatched advisory on the toolchain that builds every release sits at the
bottom of the queue.

## Is `info` by design?

It was, for an older shape of the finding. `advisory_finding/6` hard-codes
`:info` from the time the finding listed everything upstream had published and
a human read the ranges. Since then an advisory is dropped when:

- a patched release at or below the pin exists (`patched?/2`),
- the pin is outside its parsed range (`affects_pin?/2`, B-3232),
- an operator waived it with a reason and a review date.

What remains affects the pinned version or has a range that could not be
parsed. The sibling checks (`DependencyFreshnessCheck`, `HostPackageScan`)
already carry the real rating, because severity drives display and ordering
while the rule's tier decides paging. The rule's moduledoc also promises that
severity reflects the execution path; the code only changes the message text.

So: a defect, not a design.

## Change

`VendorArtifactCheck.advisory_severity/2` (pure):

| Case | Severity |
| --- | --- |
| artifact not in the execution path | info |
| worst confirmed advisory is critical | critical |
| worst confirmed advisory is high, medium or unrated | warning |
| worst confirmed advisory is low | info |
| any range could not be parsed (undecided) | at least warning |

"Confirmed" = the pin is inside the advisory's parsed range. Currency findings
stay `info`. Routing stays `:notify`: nobody is paged. The moduledoc of the
rule is brought in line.

## Tests (written first)

`test/ops_center/jobs/vendor_artifact_check_severity_test.exs`: one test per
row of the table.
