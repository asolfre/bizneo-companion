# Plan: Count pending absences as pending

*Planned and challenged in conversation; written here when it shipped, no pending
stage.*

## Problem

A day taken off with an absence still awaiting approval counts as missing time. On
the day the user reported it, a pending full-day absence showed in **My timesheet**
as a normal workday: schedule, `0:00` logged, a `-8:00` balance, "No time logs". So
the week, month and year were all 8:00 further behind than they would be once the
absence is approved.

Bizneo itself counts the day that way: its own "Until today" figure included the
`-8:00`. The timesheet carries no sign of the absence at all, so the fix needs a
second page.

## Findings

From a HAR of **Time off → My calendar** and a `--probe --dump` of the month:

- `GET /absences/user/{userId}/calendar?template=calendar&year=Y` returns the whole
  year as 12 `calendar-month` blocks, January to December. Every day is an `<a>` cell
  with `class="day …"` and `data-month-day="N"`. The month comes only from the block's
  position.
- An absence day links to `/absences/absences/{id}` and has a `title` such as
  `<type> (Pending)` or `<type> (Approved)`. Pending ones also have class
  `unapproved`, approved ones `approved`. Half days show only in the title:
  `<type>  - (First half) (Pending)`.
- Cells marked `out` spill over from the neighbouring month. A pending day at the
  start of a month also appears, as `out`, in the previous month's grid.
- Each day's row in My timesheet carries a `data-updated-at` stamp from 02:00 the day
  before, and tomorrow's row already shows `-8:00`. Approved absences render as
  `is-absence`, "No time logs expected", with no balance. Filing the absence did not
  change the day's row; approving it did, while its stamp stayed the same.

## Design

A pending absence becomes a `PendingRequest`, just like a pending change request, so
it lands in each period's `pendingDeltaMin`. The official figure stays as Bizneo has
it, and the menu reads e.g. `missing 1:00 (official -9:00, pending +8:00)`.

1. `TimesheetParser.parsePendingAbsences(_:year:)` (`TimesheetParser.swift:185`)
   reads the 12 blocks in order. It keeps cells with classes `day` and `unapproved`,
   not `out`, a title ending in `(Pending)` and an absence link. Attributes are read
   in any order. It returns nil unless there are exactly 12 blocks, since a missing
   one would shift every date. The title goes through `stripTags`; the type is the
   title without `(Pending)`. A half day is a title containing ` - (`.
2. `Calculator.absenceRequests` (`Calculator.swift:64`) gives each pending day up to
   today its expected hours back, half of them on a half day. A day gets nothing if
   its row shows no balance (weekend, holiday, approved absence) or it is a day off
   (corrected already). Later days are left out: no period total includes them yet.
   `deltaMin` is the credit (`proposedMin` = logged + credit).
3. `BizneoClient.refresh` fetches the page alongside the hub and the month, only when
   `includePending` is on. A failed fetch or a page without 12 months only drops the
   absences and records `absencesProblem`, which `--probe` prints. The year total
   gets past months' pending absences through `computeMonthTotal`. `--dump` keeps its
   folder owner-only, since it now also holds the absence history.
4. `Calculator.mergePending` dedups on id + date, because every day of a multi-day
   absence shares its id.
5. Menu: `Mon 2 Mar: <type>  (+8:00)` in **Pending changes**; a click opens
   `/absences/my-own`. Settings: **Include pending change requests and absences**.
   `--dump` also saves `absences.html`.

## Decisions

- [x] D1 Credit: the day's full expected hours (half on a half day), not capped at
  the day's shortfall. With a 5h day on a pending half day, the uncapped credit gives
  the `+1:00` Bizneo would most likely show once approved; the cap would give `0:00`.
- [x] D2 After approval: nothing to change. Approving the absence turned the past
  day's row into an `is-absence` row with no balance, so Bizneo's own figure gained
  the hours just as the pending credit went away.
- [x] D3 Fixture: hand-written in the captured markup, with made-up ids, types and
  dates. The real page holds the tenant host, the user's profile and their dated
  absence history.
- [x] Pending days after today: neither listed nor counted.
- [x] Fetched on every refresh, no cache. The version bump to 0.6.0 ships in the
  same PR.

## Tests

`Fixtures/absences.html` holds a pending full day with its `out` copy in the previous
month, a rejected day (hypothetical: no capture shows one), an approved day, a half
day, a four-day range over a weekend whose last cell lists its attributes in another
order, a holiday and a plain day.

- `testParsePendingAbsences`: only the pending days, in the right month; type and
  half day; any attribute order; an 11-month page gives nil.
- `testAbsenceRequests`: 8:00, 4:00 and a Friday's 6:00; the weekend and a later day
  get nothing; both days of one absence stay listed; a day off and a row without a
  balance get nothing; in the snapshot, week and month official stay as the rows have
  them while the absences land in pending, and today's absence clears today.
- `--selftest` mirrors both.

## Verification

- `swift test`: 13 tests, 0 failures; `--selftest` passes. Nine negative controls
  (skip the `out` check, accept any title, drop the 12-month guard, ignore half days,
  count later days, full credit on half days, credit rows without a balance, credit
  day-off days, dedup by id only) each fail the new tests.
- Offline, against a captured calendar (full page and htmx fragment) and the month's
  timesheet: only the pending day already past got its 8:00; the later pending days,
  a half day among them, got nothing yet.
- Live, a test build's `--probe`: week and month read
  `[official … + pending +8:00]`, the year the same, today no pending, and the day
  listed as `absence <type> (+8:00)`. The app's plain request, without the htmx
  headers the browser sends, returned the full calendar page, which parses the same.
- Not covered by tests: the fetch and wiring in `BizneoClient` (it needs live
  Bizneo) and the menu line, checked only through `--probe`.
- After a real approval, the released 0.6.0's `--probe`: the day showed as approved
  in the calendar and as `is-absence` without a balance in the timesheet, nothing
  was left pending, and week and month matched Bizneo's "Until today" figure.

## Known limits

- **Hour-based absences** were never seen (none in the user's history). They would
  get a full or half day's credit, depending on their title.
- **The page's labels are English** (`(Pending)`), like the "Until today" and "Total
  scheduled" labels the app already relies on.
- **Past months are cached for up to 3 hours**, like their change requests. A past
  absence approved meanwhile stays pending in the year total until the cache expires.
