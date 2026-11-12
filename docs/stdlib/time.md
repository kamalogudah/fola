# Time, Date and DateTime

`Time` is built in; `Date` and `DateTime` are too (`require 'date'` and
`require 'time'` are accepted). They follow Ruby's APIs closely, including
`strftime` directives, parsing, time zone handling and calendar
arithmetic. For localized formats (`I18n.l`), see
[internationalization](../i18n.md).

```ruby
t = Time.new(2026, 9, 30, 21, 9, 4.25, "+03:00")
t.year                        # => 2026
t.wday                        # => 3
t.strftime("%Y-%m-%d %H:%M %z")   # => "2026-09-30 21:09 +0300"
t.iso8601                     # => "2026-09-30T21:09:04+03:00"
t.utc                         # => 2026-09-30 18:09:04.25 UTC
(t + 86400).day               # => 1
Time.at(0).utc                # => 1970-01-01 00:00:00 UTC

d = Date.new(2026, 9, 30)
d + 1                         # => #<Date: 2026-10-01 ...>
d >> 1                        # => #<Date: 2026-10-30 ...>   (one month later)
(Date.new(2026, 12, 25) - d).to_i  # => 86
Date.parse("Sep 30 2026")
Date.strptime("30/09/2026", "%d/%m/%Y")
```

## Time zones

A `Time` carries a UTC offset. The local zone comes from `TZ` (a zone name
looked up in the system's zoneinfo, or a POSIX rule like
`EST5EDT,M3.2.0,M11.1.0`), else `/etc/localtime`, else UTC. Methods that
take a zone accept `"UTC"`/`"Z"`, an offset (`"+03:00"`, `"-0500"`, or
seconds), or a zone name, as the trailing argument or `in:`.

## Time

### Creating

| Method | Description |
|---|---|
| `Time.now(in: zone = nil)` | The current time. |
| `Time.new(year, month = 1, day = 1, hour = 0, min = 0, sec = 0, zone = nil, in: nil)` | A time in the local zone or `zone`. `month` may be a name (`"jan"`); `sec` may be fractional; out-of-range days carry over (`Feb 30` is `Mar 1`). `Time.new` with no arguments is now; `Time.new(string)` parses `"YYYY-MM-DD HH:MM:SS[.frac] [zone]"`. |
| `Time.at(seconds, subsec = 0, unit = :microsecond, in: nil)` | The time `seconds` after the epoch (an Integer, Float, or Time); `unit` is `:millisecond`, `:usec`/`:microsecond` or `:nsec`/`:nanosecond`. |
| `Time.utc(...)`, `Time.gm(...)` | As `Time.new`, in UTC. |
| `Time.local(...)`, `Time.mktime(...)` | As `Time.new`, in the local zone. |

### Fields

| Method | Description |
|---|---|
| `year`, `month`, `mon`, `day`, `mday`, `hour`, `min`, `sec` | Calendar fields. |
| `usec`, `tv_usec`, `nsec`, `tv_nsec` | The fraction of the second in micro- or nanoseconds. |
| `wday`, `yday` | Day of the week (Sunday is 0) and of the year (from 1). |
| `sunday?`, `monday?`, `tuesday?`, `wednesday?`, `thursday?`, `friday?`, `saturday?` | Whether it falls on that day. |
| `zone` | The zone abbreviation (`"UTC"`, `"EST"`), or `nil` for a fixed offset. |
| `utc_offset`, `gmt_offset`, `gmtoff` | Seconds east of UTC. |
| `utc?`, `gmt?` | Whether it is in UTC. |
| `dst?`, `isdst` | Whether daylight saving time is in effect. |
| `to_i`, `tv_sec` | Seconds since the epoch. |
| `to_f` | Seconds since the epoch, with the fraction. |
| `to_a` | `[sec, min, hour, day, month, year, wday, yday, isdst, zone]`. |

### Zones

| Method | Description |
|---|---|
| `utc`, `gmtime` | Switch this Time to UTC (changing it) and return it. |
| `localtime(zone = nil)` | Switch to the local zone, or `zone`. |
| `getutc`, `getgm` | A copy in UTC. |
| `getlocal(zone = nil)` | A copy in the local zone, or `zone`. |

### Arithmetic and comparison

| Method | Description |
|---|---|
| `+(seconds)`, `-(seconds)` | A Time that many (possibly fractional) seconds later or earlier. |
| `-(time)` | The difference in seconds, as a Float. |
| `<=>`, `==`, `<`, `<=`, `>`, `>=`, `eql?` | Compare instants; `<=>` is `nil` against a non-Time. |
| `round(digits = 0)`, `floor(digits = 0)`, `ceil(digits = 0)` | Round the fraction of a second to `digits` decimal places. |

### Formatting

| Method | Description |
|---|---|
| `to_s` | `2026-09-30 21:09:04 +0300` (`UTC` for UTC). |
| `inspect` | As `to_s`, with any fraction of a second. |
| `strftime(format)` | Ruby's directives: `%Y %C %y %m %B %b %h %d %e %j %H %k %I %l %M %S %L %N %3N %6N %9N %p %P %A %a %u %w %U %W %G %g %V %z %:z %::z %Z %s %F %T %D %R %r %c %x %X %v %+ %n %t %%`, with the `-` (no padding), `_` (space padding), `0`, `^` (upcase) and `#` (swap case) flags and a width (`%10B`). |
| `iso8601(digits = 0)`, `xmlschema(digits = 0)` | `2026-09-30T21:09:04+03:00`, with `digits` of fraction; `Z` for UTC. |
| `httpdate` | `Wed, 30 Sep 2026 18:09:04 GMT`. |
| `rfc2822`, `rfc822` | `Wed, 30 Sep 2026 21:09:04 +0300`. |
| `ctime`, `asctime` | `Wed Sep 30 21:09:04 2026`. |

### Conversions

`to_time` (the Time itself), `to_date` (its calendar date), `to_datetime`.

## Date

### Creating

| Method | Description |
|---|---|
| `Date.new(year = -4712, month = 1, day = 1)`, `Date.civil(...)` | A calendar date. Negative months and days count from the end (`Date.new(2024, 2, -1)` is Feb 29); an invalid date raises `Date::Error`. |
| `Date.today` | Today, in the local zone. |
| `Date.jd(jd)` | The date of a Julian Day Number. |
| `Date.ordinal(year, yday)` | The `yday`th day of `year`. |
| `Date.parse(text)` | A date in almost any common notation: ISO 8601 (`2026-09-30`, `20260930`), `2026/9/30`, `30/09/2026` and `30.09.2026` (day first), `10/11/12` (year first), `Sep 30 2026`, `September 30, 2026`, `30th Sept 2026`, RFC 2822 and HTTP dates, and timestamps (the time is ignored). |
| `Date.strptime(text, format = "%F")` | Parse with `strftime` directives. |
| `Date.iso8601(text)`, `Date.rfc3339(text)`, `Date.xmlschema(text)` | Parse those formats strictly. |

`Date.valid_date?(y, m, d)`, `valid_civil?`, `valid_ordinal?(y, yday)` and
`valid_jd?(jd)` check arguments without raising; `Date.leap?(year)` and
`gregorian_leap?(year)` test leap years. Constants: `Date::MONTHNAMES`,
`ABBR_MONTHNAMES`, `DAYNAMES`, `ABBR_DAYNAMES` (index 0 is `nil` for the
month lists and Sunday for the day lists), `Date::ITALY` (the Gregorian
reform's Julian Day), and `Date::Error`.

### Fields

| Method | Description |
|---|---|
| `year`, `month`, `mon`, `day`, `mday`, `wday`, `yday` | Calendar fields. |
| `cwyear`, `cweek`, `cwday` | ISO 8601 week-based year, week (1-53) and day (Monday is 1). |
| `jd`, `mjd` | Julian and Modified Julian Day Numbers. |
| `leap?` | Whether its year is a leap year. |
| `sunday?` ... `saturday?` | Whether it falls on that day. |

### Arithmetic and iteration

| Method | Description |
|---|---|
| `+(days)`, `-(days)` | A date that many days later or earlier. |
| `-(date)` | The difference in days, as a `Rational` (`(86/1)`); `to_i` gives the Integer. |
| `>>(months)`, `<<(months)` | That many months later or earlier, clamping the day to the month's length (`Jan 31 >> 1` is Feb 28). |
| `next_day(n = 1)`, `prev_day(n = 1)`, `next_month(n = 1)`, `prev_month(n = 1)`, `next_year(n = 1)`, `prev_year(n = 1)` | Step by days, months or years. |
| `next`, `succ` | The next day. |
| `upto(max) { \|date\| }`, `downto(min) { \|date\| }`, `step(limit, by = 1) { \|date\| }` | Iterate over dates. |
| `<=>`, `==`, `===`, `<`, `<=`, `>`, `>=`, `eql?` | Compare with another Date, a DateTime, or a Julian Day Number. |

### Formatting and conversion

`to_s` and `iso8601`/`xmlschema` give `2026-09-30`; `rfc3339`
(`2026-09-30T00:00:00+00:00`), `httpdate`, `rfc2822`/`rfc822`,
`ctime`/`asctime` and `strftime(format = "%F")` work as for Time;
`inspect` is `#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>`.
`to_date`, `to_datetime` and `to_time` (midnight in the local zone)
convert.

## DateTime

A `Date` with a time of day and a UTC offset. `DateTime.new(year, month,
day, hour = 0, minute = 0, second = 0, offset = "+00:00")`, `DateTime.now`,
`DateTime.parse`, `DateTime.strptime` and `DateTime.iso8601` create one.
Besides the Date methods it has `hour`, `min`/`minute`, `sec`/`second`,
`sec_fraction`/`second_fraction` (a Rational), `offset` (a fraction of a
day, `(1/8)` for `+03:00`), `zone` (`"+03:00"`), and
`new_offset(offset = 0)`, which returns the same instant at another offset. `+` and `-` take
days, which may be fractional (`dt + Rational(1, 24)` is an hour later).
