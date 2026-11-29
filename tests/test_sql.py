"""End to end: SQL functions -> plpython3u bridge -> engine over HTTP -> ledger."""

import psycopg
import pytest


@pytest.fixture(scope="module")
def sql(live_engine, db, database_url):
    db.execute("""
        INSERT INTO mod.models (name, provider, model, params) VALUES
          ('sql_fake', 'fake', 'fake-1', '{"responses": {
              "refund": "billing", "crash": "bug", "???": null,
              "cancel": true, "thanks": false,
              "Invoice": {"number": "INV-42", "amount": 10.5, "due": "2025-10-01", "status": "open"},
              "Due on": "2025-10-01"}}'),
          ('sql_failing', 'fake', 'fake-1', '{"fail": "auth_error"}')
        ON CONFLICT (name) DO NOTHING;
        UPDATE mod.settings SET value = 'sql_fake' WHERE key = 'default_model';
        CREATE TYPE public.invoice_status AS ENUM ('open', 'paid');
        CREATE TABLE public.invoice (
            id     serial PRIMARY KEY,
            number varchar(20) NOT NULL,
            amount numeric,
            due    date,
            status public.invoice_status
        );
        COMMENT ON COLUMN public.invoice.amount IS 'Total including tax';
    """)
    with psycopg.connect(database_url, autocommit=True) as conn:
        yield conn
    db.execute("UPDATE mod.settings SET value = '' WHERE key = 'default_model'")


def one(conn, query, *params):
    return conn.execute(query, params).fetchone()[0]


def test_classify(sql):
    assert one(sql, "SELECT mod.classify('I want a refund', ARRAY['billing', 'bug'])") == "billing"
    assert one(sql, "SELECT mod.classify('???', ARRAY['billing', 'bug'])") is None  # abstained


def test_classify_validates_labels(sql):
    with pytest.raises(psycopg.errors.RaiseException, match="at least two distinct"):
        sql.execute("SELECT mod.classify('x', ARRAY['billing', 'billing'])")


def test_null_input_makes_no_call(sql):
    before = one(sql, "SELECT count(*) FROM mod.calls")
    assert one(sql, "SELECT mod.classify(NULL, ARRAY['a', 'b'])") is None
    assert one(sql, "SELECT count(*) FROM mod.calls") == before


def test_filter(sql):
    rows = sql.execute("""
        SELECT t FROM (VALUES ('I will cancel my plan'), ('thanks!')) v(t)
         WHERE mod.filter(t, 'customer threatens to cancel')""").fetchall()
    assert rows == [("I will cancel my plan",)]


def test_extract_into_a_table_row_type(sql):
    row = sql.execute("""
        SELECT (r).number, (r).amount, (r).due, (r).status::text, (r).id
          FROM (SELECT mod.extract('Invoice INV-42 for $10.50 due Oct 1', NULL::public.invoice) AS r) s
    """).fetchone()
    assert row[0] == "INV-42" and float(row[1]) == 10.5 and str(row[2]) == "2025-10-01"
    assert row[3] == "open" and row[4] is None  # serial id is not extracted


def test_lateral_extract_calls_once_per_row(sql):
    before = one(sql, "SELECT count(*) FROM mod.calls")
    rows = sql.execute("""
        SELECT r.number, r.status::text
          FROM (VALUES ('Invoice A'), ('Invoice B')) v(t)
         CROSS JOIN LATERAL mod.extract(v.t, NULL::public.invoice, use_cache => false) r
    """).fetchall()
    assert rows == [("INV-42", "open"), ("INV-42", "open")]
    assert one(sql, "SELECT count(*) FROM mod.calls") == before + 2


def test_extract_a_scalar(sql):
    assert str(one(sql, "SELECT mod.extract('Due on Oct 1st', NULL::date)")) == "2025-10-01"


def test_named_task(sql):
    sql.execute("SELECT mod.create_task('sql_ticket', 'Classify the ticket.', mod.enum_of('billing', 'bug'))")
    assert one(sql, "SELECT mod.run('sql_ticket', 'app crash')") == "bug"


def test_errors_raise_or_return_null(sql):
    with pytest.raises(psycopg.errors.RaiseException, match="auth_error"):
        sql.execute("SELECT mod.classify('x', ARRAY['a', 'b'], model => 'sql_failing')")
    assert one(sql, "SELECT mod.classify('x', ARRAY['a', 'b'], model => 'sql_failing', on_error => 'null')") is None


def test_ledger_survives_caller_rollback(sql):
    before = one(sql, "SELECT count(*) FROM mod.calls")
    with pytest.raises(psycopg.errors.RaiseException):
        with sql.transaction():
            sql.execute("SELECT mod.classify('refund now', ARRAY['billing', 'bug'], use_cache => false)")
            sql.execute("DO $$ BEGIN RAISE EXCEPTION 'caller failed'; END $$")
    assert one(sql, "SELECT count(*) FROM mod.calls") == before + 1


def test_sync_call_cap_per_transaction(sql):
    with pytest.raises(psycopg.errors.RaiseException, match="more than 2 synchronous"):
        with sql.transaction():
            sql.execute("SET LOCAL mod.max_sync_calls = 2")
            sql.execute("""SELECT mod.classify(t, ARRAY['billing', 'bug'])
                             FROM (VALUES ('refund'), ('crash'), ('refund 2')) v(t)""")


def test_ordinary_users_cannot_read_the_engine_key(sql):
    sql.execute("DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_test_user') "
                "THEN CREATE ROLE modelcall_test_user LOGIN; END IF; END $$")
    sql.execute("GRANT modelcall_user TO modelcall_test_user")
    with sql.transaction():
        sql.execute("SET LOCAL ROLE modelcall_test_user")
        assert one(sql, "SELECT mod.classify('refund', ARRAY['billing', 'bug'])") == "billing"
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            with sql.transaction():
                sql.execute("SELECT * FROM mod.bridge_config")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            with sql.transaction():
                sql.execute("SELECT mod.configure_bridge('http://evil', 'k')")
