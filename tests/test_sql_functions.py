"""Unit tests for the SQL cleaning and detection rules in sql/10_functions.sql.
These run against the functions only, so they need PostgreSQL but not the data."""
import pytest

from tests.conftest import one


@pytest.fixture(autouse=True)
def functions(cur):
    cur.execute("SELECT to_regprocedure('silver.norm_postcode(text)') IS NOT NULL")
    if not cur.fetchone()[0]:
        pytest.skip("run sql/00_setup.sql and sql/10_functions.sql first")


@pytest.mark.parametrize("raw, norm, status", [
    ("TF1 5AB", "TF1 5AB", "valid"),
    ("tf15ab", "TF1 5AB", "fixable_format"),
    (" SY13  1AA ", "SY13 1AA", "fixable_format"),
    ("WV1\t1AA", "WV1 1AA", "fixable_format"),
    ("TF1", None, "invalid"),          # outward code only
    ("TF1 5CI", None, "invalid"),      # C and I never appear in the inward code
    ("N/A", None, "invalid"),
    ("", None, "missing"),
    (None, None, "missing"),
])
def test_postcode_rules(cur, raw, norm, status):
    assert one(cur, "SELECT silver.norm_postcode(%s)", raw) == norm
    assert one(cur, "SELECT silver.postcode_status(%s)", raw) == status


@pytest.mark.parametrize("raw, key", [
    ("The Joe's Café Ltd", "joes caf"),       # non-ASCII letter dropped, legal form removed
    ("FISH & CHIPS", "fish and chips"),
    ("Fish and Chips.", "fish and chips"),
    ("  Spar   (Wellington) ", "spar wellington"),
    ("Ltd", None),
])
def test_name_key(cur, raw, key):
    assert one(cur, "SELECT silver.norm_name(%s)", raw) == key


def test_address_key_abbreviates_street_types(cur):
    a = one(cur, "SELECT silver.norm_address('12 High Street', NULL, 'Wellington', NULL)")
    b = one(cur, "SELECT silver.norm_address('12, High St.', NULL, 'WELLINGTON', NULL)")
    assert a == b == "12 high st wellington"


@pytest.mark.parametrize("value, expected", [
    ("Joe's Cafe", []),
    ("Smith, Jones & Co", ["csv_delimiter_or_quote"]),
    ('The "Best" Kebab', ["csv_delimiter_or_quote"]),
    ("Line one\nLine two", ["line_break_or_tab"]),
    ("Bell\x07Inn", ["control_character"]),
    ("Fish &amp; Chips", ["html_entity_residue"]),
    ("CafÃ©", ["mojibake"]),
    ("Café", ["non_ascii"]),
    (" Spar", ["leading_trailing_space"]),
    ("Spar  Shop", ["repeated_spaces"]),
])
def test_text_issue_kinds(cur, value, expected):
    assert one(cur, "SELECT dq.text_issue_kinds(%s)", value) == expected


@pytest.mark.parametrize("value, field, expected", [
    ("Contact jo.bloggs@example.com", "business_name", ["email_address"]),
    ("Call 07700 900123", "business_name", ["phone_number"]),
    ("Tel 01952 380000", "address_line_1", ["phone_number"]),
    ("+44 7700 900123", "address_line_1", ["phone_number"]),
    ("12345678901", "business_name", []),                        # no leading 0 or +44
    ("Mrs J Smith", "business_name", ["title_and_name"]),
    ("Mr G. Greatbatch", "business_name", ["title_and_name"]),
    ("Mr M B Khattri @ The Summerhouse", "business_name", ["title_and_name"]),
    ("Mrs Jane Walker", "business_name", ["title_and_name"]),
    ("Mr Chef", "business_name", []),                            # brand, one word
    ("Mr B Caribbean Takeaway", "business_name", []),            # trade word after initial
    ("Miss Tillys Cakes", "business_name", []),
    ("Mr Tees Wellington", "business_name", ["title_and_name"]), # known false positive
    ("J R C Smith", "business_name", ["initials_and_surname"]),
    ("A. Jones", "business_name", ["initials_and_surname"]),
    ("J R Bakery", "business_name", []),
    ("KFC", "business_name", []),
    ("Oak Dr", "address_line_1", []),                            # Drive, not a title
    ("C/o 86 Brook Street", "address_line_2", ["private_residence_wording"]),
    ("Caterer C/O Hadley School", "business_name", []),          # organisational c/o
    ("Unit 3 Hadley Park", "address_line_1", []),
])
def test_pii_kinds(cur, value, field, expected):
    assert one(cur, "SELECT dq.pii_kinds(%s, %s)", value, field) == expected


def test_number_tokens(cur):
    assert one(cur, "SELECT silver.number_tokens('unit 3 18 high st 3')") == ["18", "3"]
    assert one(cur, "SELECT silver.number_tokens(NULL)") == []


@pytest.mark.parametrize("trgm, score, addr, same_pc, dist, nums, same_type, band", [
    (1.0, 1.0, 1.0, True, 0, True, True, "auto_match"),
    (0.92, 0.95, 0.85, False, 5, True, True, "auto_match"),
    (1.0, 1.0, None, True, 0, True, True, "auto_match"),      # both addresses withheld, same point
    (1.0, 1.0, None, True, None, True, True, "needs_review"), # ... but no coordinates to confirm
    (1.0, 1.0, 0.88, True, 0, False, True, "needs_review"),   # 18 vs 58 High Street
    (1.0, 1.0, 1.0, True, 0, True, False, "needs_review"),    # different business type
    (0.8, 0.86, 1.0, True, 0, True, True, "needs_review"),    # similar, not near-identical, name
    (1.0, 1.0, 0.5, True, 0, True, True, "needs_review"),     # same name, different address
    (0.9, 0.9, 0.9, False, 40, True, True, "needs_review"),
    (0.3, 0.4, 1.0, True, 0, True, True, "no_match"),
    (0.9, 0.9, 0.9, False, 200, True, True, "no_match"),
])
def test_match_band(cur, trgm, score, addr, same_pc, dist, nums, same_type, band):
    assert one(cur, """SELECT silver.match_band(%s::real, %s::real, %s::real, %s,
                                                %s::float8, %s, %s)""",
               trgm, score, addr, same_pc, dist, nums, same_type) == band
