//// What the validators do not show of reading a transaction.

use aiken/interval.{Finite, Interval, IntervalBound}
use xfn/token/tx

test a_window_ends_where_it_says() {
  let until = fn(end: Int, is_inclusive: Bool) {
    Interval {
      lower_bound: IntervalBound { bound_type: Finite(0), is_inclusive: True },
      upper_bound: IntervalBound { bound_type: Finite(end), is_inclusive },
    }
  }
  and {
    tx.end_of(until(5, True)) == 6,
    tx.end_of(until(5, False)) == 5,
  }
}
