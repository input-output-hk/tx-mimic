//! Fixed-point formatting as Haskell's `showFFloat (Just d)` does it: the
//! shortest decimal that reads back as the same number, rounded to `d`
//! places with ties to even. (Rust's `{:.d}` rounds the exact binary value
//! instead, so a value printed as 58.84175 becomes 58.8417 there and 58.8418
//! here.) Keeps reports byte-identical to the Haskell reference (D24).

pub fn fixed(x: f64, places: usize) -> String {
    if !x.is_finite() {
        return format!("{x}");
    }
    let shortest = format!("{}", x.abs()); // never uses an exponent
    let (int_part, frac_part) = shortest.split_once('.').unwrap_or((&shortest, ""));
    let mut digits: Vec<u8> = int_part
        .bytes()
        .chain(
            frac_part
                .bytes()
                .chain(std::iter::repeat(b'0'))
                .take(places),
        )
        .map(|b| b - b'0')
        .collect();
    // GHC's `roundTo`: up when the first dropped digit is above 5, or 5 with
    // anything after it; an exact half goes to the even neighbour
    let dropped = frac_part.as_bytes().get(places..).unwrap_or(&[]);
    let round_up = match dropped.first() {
        Some(&d) if d > b'5' => true,
        Some(&b'5') => {
            let exact_half = dropped[1..].iter().all(|&d| d == b'0');
            let prev_odd = digits.last().is_some_and(|d| d % 2 == 1);
            !exact_half || prev_odd
        }
        _ => false,
    };
    if round_up {
        let mut i = digits.len();
        loop {
            if i == 0 {
                digits.insert(0, 1);
                break;
            }
            i -= 1;
            if digits[i] == 9 {
                digits[i] = 0;
            } else {
                digits[i] += 1;
                break;
            }
        }
    }
    let split = digits.len() - places;
    let text: String = digits.iter().map(|d| char::from(b'0' + d)).collect();
    let (i, f) = text.split_at(split);
    // as Haskell: any negative value keeps its sign, even when it rounds to 0
    let sign = if x < 0.0 { "-" } else { "" };
    if places == 0 {
        format!("{sign}{i}")
    } else {
        format!("{sign}{i}.{f}")
    }
}

#[cfg(test)]
mod tests {
    use super::fixed;

    #[test]
    fn rounds_the_shortest_decimal_with_ties_to_even() {
        assert_eq!(fixed(58.84175, 4), "58.8418");
        assert_eq!(fixed(2.75485, 4), "2.7548");
        assert_eq!(fixed(5.40625, 4), "5.4062");
        assert_eq!(fixed(5.406251, 4), "5.4063");
        assert_eq!(fixed(0.99995, 4), "1.0000");
        assert_eq!(fixed(9.9996, 3), "10.000");
        assert_eq!(fixed(-0.25, 1), "-0.2");
        assert_eq!(fixed(0.35, 1), "0.4");
        assert_eq!(fixed(2.0, 3), "2.000");
        assert_eq!(fixed(0.0, 4), "0.0000");
        assert_eq!(fixed(-0.0, 4), "0.0000");
        assert_eq!(fixed(-0.00001, 4), "-0.0000");
        assert_eq!(fixed(1e-7, 4), "0.0000");
        assert_eq!(fixed(123456.789, 2), "123456.79");
    }
}
