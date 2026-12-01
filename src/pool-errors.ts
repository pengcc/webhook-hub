import type { FastifyBaseLogger } from 'fastify';
import type { Pool } from 'pg';

type Logger = Pick<FastifyBaseLogger, 'error'>;

/**
 * pg emits 'error' on a pool when an idle connection breaks (Postgres
 * restarts, a backend is terminated, the network drops). An EventEmitter with
 * no 'error' listener throws, so without this the whole process would crash,
 * webhook ingestion included, until Docker restarts it. The pool discards the
 * broken connection itself and opens a new one on the next query, so logging
 * is all that is needed. Errors on a connection that is in use reach the
 * caller's query instead and do not come through here.
 */
export function logPoolErrors(pool: Pool, name: string, logger: Logger): Pool {
  pool.on('error', (error) => {
    logger.error(
      { err: error, pool: name },
      'idle database connection failed; the pool will open a new one'
    );
  });
  return pool;
}
