<?php

namespace App\Connector;

/**
 * Reads SHOW GRANTS and answers "may this user do X on table Y?".
 * Also lists what is more than the connector needs (so their IT can remove it).
 */
class Grants
{
    /** @var list<array{privs: list<string>, db: string, table: string}> */
    protected array $rules = [];

    public function __construct(protected array $lines, protected string $database, protected bool $checked = true)
    {
        foreach ($lines as $line) {
            if (! preg_match('/^GRANT\s+(.+?)\s+ON\s+(?:TABLE\s+)?(\S+)\s+TO\s/i', $line, $m)) {
                continue; // GRANT role TO user, PROXY, ...
            }
            $privs = array_map(
                fn ($p) => strtoupper(trim(preg_replace('/\(.*?\)/', '', $p))),
                preg_split('/,(?![^(]*\))/', $m[1])
            );
            [$db, $table] = array_pad(explode('.', str_replace('`', '', $m[2]), 2), 2, '*');
            $this->rules[] = ['privs' => $privs, 'db' => $db, 'table' => $table];
        }
    }

    /** false when the database is not MySQL (tests, SQLite): nothing to check. */
    public function checked(): bool
    {
        return $this->checked;
    }

    public function can(string $priv, string $table): bool
    {
        if (! $this->checked) {
            return true;
        }
        foreach ($this->rules as $r) {
            $dbOk = $r['db'] === '*' || $this->same($r['db'], $this->database);
            $tableOk = $r['table'] === '*' || strcasecmp($r['table'], $table) === 0;
            if ($dbOk && $tableOk && (in_array(strtoupper($priv), $r['privs'], true) || in_array('ALL PRIVILEGES', $r['privs'], true) || in_array('ALL', $r['privs'], true))) {
                return true;
            }
        }

        return false;
    }

    /** @return list<string> what is missing to work */
    public function missing(): array
    {
        $out = [];
        foreach (Cms::NEEDS as $t) {
            if (! $this->can('SELECT', $t)) {
                $out[] = "SELECT on $t";
            }
        }
        if (! $this->can('INSERT', 'invoicestatuses')) {
            $out[] = 'INSERT on invoicestatuses';
        }

        return $out;
    }

    /**
     * @return list<string> rights that are more than needed (UPDATE, DELETE, DROP...).
     *                      DELETE on invoicestatuses and INSERT on trackstatuses are fine when their switches are on.
     */
    public function extra(): array
    {
        if (! $this->checked) {
            return [];
        }
        $out = [];
        foreach ($this->rules as $r) {
            if ($r['db'] !== '*' && ! $this->same($r['db'], $this->database)) {
                continue;
            }
            $where = ($r['db'] === '*' ? 'all databases' : $r['db']).($r['table'] === '*' ? '' : '.'.$r['table']);
            foreach ($r['privs'] as $p) {
                if (in_array($p, ['USAGE', 'SELECT'], true)) {
                    continue;
                }
                if ($p === 'INSERT' && in_array($r['table'], ['invoicestatuses', 'activity_log'], true)) {
                    continue;
                }
                if ($p === 'INSERT' && $r['table'] === 'trackstatuses') { // "Add our standard statuses" (C9) and the allow_create switch
                    continue;
                }
                if ($p === 'DELETE' && $r['table'] === 'invoicestatuses' && Settings::on('allow_delete')) {
                    continue;
                }
                $out[] = "$p on $where";
            }
        }

        return array_values(array_unique($out));
    }

    /** One line for the screen: "SELECT (6 tables) · INSERT invoicestatuses, activity_log · no UPDATE, no DELETE". */
    public function summary(): string
    {
        if (! $this->checked) {
            return 'not MySQL: permissions not checked';
        }
        $sel = count(array_filter(Cms::NEEDS, fn ($t) => $this->can('SELECT', $t)));
        $ins = array_values(array_filter(['invoicestatuses', 'activity_log', 'trackstatuses'], fn ($t) => $this->can('INSERT', $t)));
        $parts = ["SELECT ($sel tables)", 'INSERT '.($ins ? implode(', ', $ins) : 'none')];
        $parts[] = $this->can('UPDATE', 'invoicestatuses') ? 'UPDATE allowed (not needed)' : 'no UPDATE';
        $parts[] = $this->can('DELETE', 'invoicestatuses') ? 'DELETE allowed' : 'no DELETE';

        return implode(' · ', $parts);
    }

    protected function same(string $pattern, string $db): bool
    {
        // In GRANT ... ON `cms\_calgary`.*, "\_" is a plain underscore, "_" any one letter, "%" anything.
        $re = '';
        for ($i = 0, $n = strlen($pattern); $i < $n; $i++) {
            $c = $pattern[$i];
            if ($c === '\\' && $i + 1 < $n) {
                $re .= preg_quote($pattern[++$i], '/');
            } elseif ($c === '%') {
                $re .= '.*';
            } elseif ($c === '_') {
                $re .= '.';
            } else {
                $re .= preg_quote($c, '/');
            }
        }

        return preg_match('/^'.$re.'$/i', $db) === 1;
    }

    /** The name for the limited user: never root or an admin name from a test .env. */
    public static function suggestedUser(string $current): string
    {
        $current = trim($current);

        return $current === '' || in_array(strtolower($current), ['root', 'admin', 'admin_cms'], true) ? 'dispatch_connector' : $current;
    }

    /** The commands their IT runs once as the MySQL admin (Plesk: plesk db). */
    public static function guide(string $database, string $user = 'dispatch_connector', string $host = 'localhost'): string
    {
        $db = '`'.str_replace('`', '', $database).'`';
        $u = "'".$user."'@'".$host."'";

        return implode("\n", [
            "CREATE USER $u IDENTIFIED BY 'TYPE-A-LONG-PASSWORD-HERE';",
            "GRANT SELECT ON $db.* TO $u;",
            "GRANT INSERT ON $db.`invoicestatuses` TO $u;",
            "GRANT INSERT ON $db.`activity_log` TO $u;",
            '-- removes only its own wrong row when Dispatch System undoes a status (customer sees a clean history):',
            "GRANT DELETE ON $db.`invoicestatuses` TO $u;",
            '-- only adds new statuses when Dispatch System asks ("Add our standard statuses"); never changes old ones:',
            "GRANT INSERT ON $db.`trackstatuses` TO $u;",
            'FLUSH PRIVILEGES;',
        ]);
    }

    /** The one line their IT runs so the connector may add statuses. */
    public static function addStatusesLine(string $database, string $user, string $host = 'localhost'): string
    {
        return 'GRANT INSERT ON `'.str_replace('`', '', $database)."`.`trackstatuses` TO '".$user."'@'".$host."';";
    }
}
