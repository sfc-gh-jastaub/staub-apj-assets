/**
 * The ONLY place this app talks to Snowflake, and the only place a credential
 * exists (spec C10: the console reads and writes through its own API routes and
 * holds no Snowflake credentials in client-side code).
 *
 * Nothing here may be imported from a client component. Every caller is an API
 * route handler.
 *
 * SAR-READY BY DESIGN
 * Two auth modes, chosen from the environment rather than from a code change, so
 * deploying to Snowpark Container Services later is configuration:
 *
 *   local      reads the PAT from the token file that `snow` already uses, and
 *              authenticates as PROGRAMMATIC_ACCESS_TOKEN.
 *   container  reads the OAuth token SPCS injects at
 *              /snowflake/session/token and uses the injected host/account.
 *
 * The role is NOT switched after connect. A PAT-bound session can reject
 * `USE ROLE`, and the connection's own default role is already correct.
 */
import snowflake from 'snowflake-sdk';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import path from 'node:path';

// Quieten the SDK: it logs at INFO to stdout by default and drowns the dev server.
snowflake.configure({ logLevel: 'ERROR', additionalLogToConsole: false });

const SPCS_TOKEN_PATH = '/snowflake/session/token';

const DEFAULTS = {
  account: 'SFSEEUROPE-DEMO_STAUB_US_WEST_2_PRIMARY',
  username: 'jastaub',
  role: 'accountadmin',
  warehouse: 'MORTGAGE_DEMO_WH',
  database: 'MORTGAGE_DEMO',
  schema: 'CORE',
  tokenFile: path.join(homedir(), '.snowflake', 'staub_uswest_primary_pat.txt'),
};

function isContainer(): boolean {
  try {
    readFileSync(SPCS_TOKEN_PATH, 'utf8');
    return true;
  } catch {
    return false;
  }
}

function connectionOptions(): snowflake.ConnectionOptions {
  const common = {
    warehouse: process.env.SNOWFLAKE_WAREHOUSE ?? DEFAULTS.warehouse,
    database: process.env.SNOWFLAKE_DATABASE ?? DEFAULTS.database,
    schema: process.env.SNOWFLAKE_SCHEMA ?? DEFAULTS.schema,
    clientSessionKeepAlive: true,
  };

  if (isContainer()) {
    // SPCS injects an OAuth token and the host/account to use.
    return {
      ...common,
      account: process.env.SNOWFLAKE_ACCOUNT!,
      host: process.env.SNOWFLAKE_HOST,
      authenticator: 'OAUTH',
      token: readFileSync(SPCS_TOKEN_PATH, 'utf8'),
    } as snowflake.ConnectionOptions;
  }

  const tokenFile = process.env.SNOWFLAKE_TOKEN_FILE ?? DEFAULTS.tokenFile;
  let pat: string;
  try {
    pat = readFileSync(tokenFile, 'utf8').trim();
  } catch (e) {
    throw new Error(
      `Could not read the Snowflake PAT from ${tokenFile}. ` +
        `Set SNOWFLAKE_TOKEN_FILE, or check the token file the ` +
        `staub_uswest_primary_pat connection uses. Underlying error: ${String(e)}`,
    );
  }

  return {
    ...common,
    account: process.env.SNOWFLAKE_ACCOUNT ?? DEFAULTS.account,
    username: process.env.SNOWFLAKE_USER ?? DEFAULTS.username,
    role: process.env.SNOWFLAKE_ROLE ?? DEFAULTS.role,
    authenticator: 'PROGRAMMATIC_ACCESS_TOKEN',
    password: pat,
  } as snowflake.ConnectionOptions;
}

/**
 * One pool for the process. The console polls at 1s, so opening a connection per
 * request would spend more time on handshakes than on queries.
 */
type Pool = ReturnType<typeof snowflake.createPool>;
let pool: Pool | null = null;

function getPool(): Pool {
  if (!pool) {
    pool = snowflake.createPool(connectionOptions(), { max: 6, min: 1 });
  }
  return pool;
}

export type Row = Record<string, unknown>;

/**
 * Run a statement and return its rows.
 *
 * Binds are always passed as binds — never interpolated. A run id arrives from the
 * URL, so string-building the SQL would put a user-supplied value straight into a
 * statement.
 */
export async function query<T = Row>(sqlText: string, binds: unknown[] = []): Promise<T[]> {
  const p = getPool();
  return p.use(
    (conn) =>
      new Promise<T[]>((resolve, reject) => {
        conn.execute({
          sqlText,
          binds: binds as snowflake.Binds,
          complete: (err, _stmt, rows) => {
            if (err) reject(err);
            else resolve((rows ?? []) as T[]);
          },
        });
      }),
  );
}

/**
 * Call a stored procedure and return its single scalar result, parsed if it is JSON.
 *
 * The procedures in this build return a JSON string describing what they did — and
 * they REFUSE rather than throw in the cases that matter (SP_REVERT_RUN on a
 * RUNNING run, SP_RESET_RUNS while a run is live). That refusal is meaningful
 * output, so it is returned to the caller as-is rather than being translated or
 * swallowed.
 */
export async function callProcedure(
  name: string,
  args: unknown[] = [],
): Promise<{ ok: true; result: unknown } | { ok: false; error: string }> {
  const placeholders = args.map(() => '?').join(', ');
  const sqlText = `CALL ${name}(${placeholders})`;
  try {
    const rows = await query<Row>(sqlText, args);
    const raw = rows.length ? Object.values(rows[0])[0] : null;
    if (typeof raw === 'string') {
      try {
        return { ok: true, result: JSON.parse(raw) };
      } catch {
        return { ok: true, result: raw };
      }
    }
    return { ok: true, result: raw };
  } catch (e) {
    // Surface the database's own message. A procedure that refuses is telling the
    // operator something true about the run's state.
    return { ok: false, error: e instanceof Error ? e.message : String(e) };
  }
}

/** VARIANT columns arrive as JSON strings. Parse defensively; never throw at render. */
export function parseVariant<T = unknown>(value: unknown): T | null {
  if (value == null) return null;
  if (typeof value === 'object') return value as T;
  if (typeof value === 'string') {
    try {
      return JSON.parse(value) as T;
    } catch {
      return null;
    }
  }
  return null;
}
