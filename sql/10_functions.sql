-- Reusable cleaning and detection functions. Kept as functions so tests/test_sql_functions.py
-- can unit-test the rules on small, known inputs.

-- Safe casts: return NULL instead of failing the load on a bad value.
CREATE OR REPLACE FUNCTION silver.try_int(t text) RETURNS integer
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(t) ~ '^-?[0-9]{1,9}$' THEN btrim(t)::integer END
$$;

CREATE OR REPLACE FUNCTION silver.try_numeric(t text) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(t) ~ '^-?[0-9]+(\.[0-9]+)?$' THEN btrim(t)::numeric END
$$;

CREATE OR REPLACE FUNCTION silver.try_date(t text) RETURNS date
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(t) ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN btrim(t)::date END
$$;

-- UK postcode: upper-case, strip all whitespace, re-insert the single space before the
-- inward code. Returns NULL if the result is not a valid postcode *shape*. (Shape only:
-- whether the postcode exists is checked against the ONSPD separately.)
CREATE OR REPLACE FUNCTION silver.norm_postcode(raw text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN p ~ '^[A-Z]{1,2}[0-9][A-Z0-9]?[0-9][ABD-HJLNP-UW-Z]{2}$'
        THEN left(p, length(p) - 3) || ' ' || right(p, 3)
    END
    FROM (SELECT upper(regexp_replace(coalesce(raw, ''), '\s', '', 'g')) AS p) s
$$;

-- missing | valid (already canonical) | fixable_format (valid once normalised) | invalid
CREATE OR REPLACE FUNCTION silver.postcode_status(raw text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN raw IS NULL OR btrim(raw) = '' THEN 'missing'
        WHEN silver.norm_postcode(raw) IS NULL THEN 'invalid'
        WHEN silver.norm_postcode(raw) = raw THEN 'valid'
        ELSE 'fixable_format'
    END
$$;

-- Business-name key for fuzzy matching: lower case, "&" -> "and", apostrophes dropped
-- (joe's -> joes), other punctuation to spaces, legal-form noise words removed.
CREATE OR REPLACE FUNCTION silver.norm_name(raw text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT nullif(btrim(regexp_replace(
        regexp_replace(
            regexp_replace(
                regexp_replace(replace(lower(coalesce(raw, '')), '&', ' and '), '[''`’]', '', 'g'),
                '[^a-z0-9]+', ' ', 'g'),
            '\m(the|ltd|limited|plc|llp|co|uk)\M', ' ', 'g'),
        '\s+', ' ', 'g')), '')
$$;

-- Address key: all lines joined, common street-type words abbreviated, punctuation removed.
CREATE OR REPLACE FUNCTION silver.norm_address(l1 text, l2 text, l3 text, l4 text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT nullif(btrim(regexp_replace(
        regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
            regexp_replace(lower(concat_ws(' ', l1, l2, l3, l4)), '[^a-z0-9]+', ' ', 'g'),
            '\mstreet\M', 'st', 'g'), '\mroad\M', 'rd', 'g'), '\mavenue\M', 'ave', 'g'),
            '\mlane\M', 'ln', 'g'), '\mdrive\M', 'dr', 'g'),
        '\s+', ' ', 'g')), '')
$$;

-- Character problems in a free-text value. Returns the list of issue codes found.
CREATE OR REPLACE FUNCTION dq.text_issue_kinds(v text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT array_remove(ARRAY[
        CASE WHEN v ~ '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]' THEN 'control_character' END,
        CASE WHEN v ~ '[\r\n\t]' THEN 'line_break_or_tab' END,
        CASE WHEN v ~ '[,"]' THEN 'csv_delimiter_or_quote' END,
        CASE WHEN v ~ '&(amp|quot|apos|lt|gt|#[0-9]+);' THEN 'html_entity_residue' END,
        CASE WHEN v ~ '(Ã.|Â|â€|�)' THEN 'mojibake' END,
        CASE WHEN v ~ '[^\x01-\x7E£]' AND v !~ '(Ã.|Â|â€|�)' THEN 'non_ascii' END,
        CASE WHEN v <> btrim(v) THEN 'leading_trailing_space' END,
        CASE WHEN v ~ '\S  +\S' THEN 'repeated_spaces' END
    ], NULL)
$$;

-- Likely personal data in a free-text value.
--   title_and_name: a title then initials and a surname ("Mrs R Owen"), or a title then a
--   2-3 word name that is the whole business name ("Mrs Jane Walker"). Trade words rule a
--   match out, so "Mr Chef" or "Mr B Caribbean Takeaway" (brands) are not flagged. Only
--   checked on the business name: in an address "Dr" is usually "Drive".
--   initials_and_surname: the whole business name is initials plus a surname ("J R Smith"),
--   typical of sole traders and farms.
--   private_residence_wording: only checked on address lines ("C/O" in a business name is
--   usually organisational, e.g. a caterer "C/O" a school).
CREATE OR REPLACE FUNCTION dq.is_trade_word(w text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
    SELECT w ~* '^(bakes?|bakery|baker|cakes?|chef|takeaway|fish|chips|pizzas?|ltd|limited|cafe|kitchen|bar|cuisine|sweets?|caribbean|chinese|indian|catering|caterers?|foods?|ices?|burgers?|kebabs?|diner|grill|shop|stores?|bistro)$'
$$;

CREATE OR REPLACE FUNCTION dq.pii_kinds(v text, field text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    WITH t AS (
        SELECT v,
               substring(v from '(?:^|[^A-Za-z])(?:Mr|Mrs|Ms|Miss|Mx|Dr)\.?\s+(?:[A-Z]\.?\s+)+([A-Z][a-z''-]+)') AS surname_after_initials,
               CASE WHEN v ~ '^(Mr|Mrs|Ms|Miss|Mx|Dr)\.?\s+[A-Z][a-z''-]+(\s+[A-Z][a-z''-]+){1,2}$'
                    THEN regexp_split_to_array(regexp_replace(v, '^\S+\s+', ''), '\s+') END AS name_words
    )
    SELECT array_remove(ARRAY[
        CASE WHEN v ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}' THEN 'email_address' END,
        CASE WHEN regexp_replace(v, '[ ()-]', '', 'g') ~ '(\+44|(^|[^0-9])0)[1-9][0-9]{8,9}([^0-9]|$)'
             THEN 'phone_number' END,
        CASE WHEN field = 'business_name' AND (
                  (surname_after_initials IS NOT NULL AND NOT dq.is_trade_word(surname_after_initials))
               OR (name_words IS NOT NULL
                   AND NOT EXISTS (SELECT 1 FROM unnest(name_words) w WHERE dq.is_trade_word(w))))
             THEN 'title_and_name' END,
        CASE WHEN field = 'business_name'
              AND v ~ '^([A-Z]\.?\s+){1,3}[A-Z][a-z''-]+$'
              AND NOT dq.is_trade_word(substring(v from '([A-Za-z''-]+)$'))
             THEN 'initials_and_surname' END,
        CASE WHEN field <> 'business_name'
              AND v ~* '(private (house|residence|dwelling|address|home)|home address|domestic (premises|kitchen|dwelling)|residential address|\mc/o\M)'
             THEN 'private_residence_wording' END
    ], NULL)
    FROM t
$$;

-- Numbers in a string, sorted and de-duplicated: "Unit 3, 18 High St" -> {18,3}.
CREATE OR REPLACE FUNCTION silver.number_tokens(t text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(array_agg(DISTINCT m[1] ORDER BY m[1]), '{}')
    FROM regexp_matches(coalesce(t, ''), '([0-9]+)', 'g') m
$$;

-- Fuzzy-match band for a candidate pair. Auto-match is deliberately conservative: a wrong
-- auto-merge loses a real business's record, a wrong "review" only costs an officer a look.
--   name_trgm     : pg_trgm similarity of the name keys
--   name_score    : best of name_trgm and normalised Levenshtein (rescues short-name typos)
--   addr_sim      : trigram similarity of the address keys (NULL if either is missing)
--   same_postcode, dist_m : location agreement
--   numbers_agree : the numbers in the names and in the addresses are identical
--                   ("18 High St" vs "58 High St", "Unit No.84" vs "No.85" are different places)
--   same_type     : same FSA business type
DROP FUNCTION IF EXISTS silver.match_band(real, real, boolean, double precision);
CREATE OR REPLACE FUNCTION silver.match_band(name_trgm real, name_score real, addr_sim real,
                                             same_postcode boolean, dist_m double precision,
                                             numbers_agree boolean, same_type boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN name_trgm >= 0.9 AND numbers_agree AND same_type
             AND (same_postcode OR dist_m <= 10)
             AND (addr_sim >= 0.8 OR (addr_sim IS NULL AND same_postcode AND dist_m <= 10))
            THEN 'auto_match'
        WHEN name_score >= 0.5
             AND (same_postcode OR dist_m <= 50)
            THEN 'needs_review'
        ELSE 'no_match'
    END
$$;
