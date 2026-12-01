import pg from 'pg';
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { logPoolErrors } from '../src/pool-errors.js';
import { createTestDb, TEST_DATABASE_URL } from './helpers.js';

let db: Awaited<ReturnType<typeof createTestDb>>;
let admin: pg.Pool;

beforeAll(async () => {
  db = await createTestDb();
  admin = new pg.Pool({ connectionString: TEST_DATABASE_URL, max: 1 });
});

afterAll(async () => {
  await admin.end();
  await db.drop();
});

describe('pool error logging', () => {
  it('logs a broken idle connection, keeps the process alive and the pool usable', async () => {
    const log = { error: vi.fn() };
    const pool = new pg.Pool({
      connectionString: TEST_DATABASE_URL,
      max: 1,
      application_name: 'pool_errors_test',
    });
    expect(logPoolErrors(pool, 'test', log)).toBe(pool);

    // Open one connection, return it to the pool, then kill its backend the
    // way a Postgres restart would.
    await pool.query('SELECT 1');
    await admin.query(
      `SELECT pg_terminate_backend(pid) FROM pg_stat_activity
        WHERE application_name = 'pool_errors_test'`
    );
    await vi.waitFor(() => expect(log.error).toHaveBeenCalledOnce());

    const [fields, message] = log.error.mock.calls[0] ?? [];
    expect(fields).toMatchObject({ pool: 'test' });
    expect(fields.err).toBeInstanceOf(Error);
    expect(String(message)).toContain('idle database connection');

    // The pool replaces the dead connection on the next query.
    const { rows } = await pool.query('SELECT 1 AS one');
    expect(rows[0]?.one).toBe(1);
    await pool.end();
  });

  it('would crash without a listener (documents why the listener exists)', async () => {
    const pool = new pg.Pool({
      connectionString: TEST_DATABASE_URL,
      max: 1,
      application_name: 'pool_errors_nolistener',
    });
    await pool.query('SELECT 1');
    const thrown = new Promise<Error>((resolve) => {
      // An unhandled 'error' event is thrown from inside the emitter; catch it
      // here instead of letting it end the test process.
      process.once('uncaughtException', resolve);
    });
    await admin.query(
      `SELECT pg_terminate_backend(pid) FROM pg_stat_activity
        WHERE application_name = 'pool_errors_nolistener'`
    );
    expect(await thrown).toBeInstanceOf(Error);
    await pool.end();
  });
});
