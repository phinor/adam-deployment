<?php
/*
 * Reads and checks a school's configuration file (config.<name>.ini) for the ADAM console. Called by lib/console.sh as
 * the deploy user. It never changes a file.
 *
 *   php school-config.php show <file>                 the file as JSON, without passwords and keys
 *   php school-config.php validate <key>              value on standard input: may the console set this? Prints the
 *                                                     section a new line belongs in
 *   php school-config.php check <old> <new> <key>     value on standard input: does the new file differ from the old one
 *                                                     in this setting only, and hold this value?
 *
 * adam-ping reads the JSON of show (app/Fleet/SchoolConfig.php there): add keys freely, but raise PROTOCOL before
 * changing or removing one, and only once adam-ping accepts both.
 */

declare(strict_types=1);

const PROTOCOL = 1;

const YES_NO = ['yes', 'no'];

/*
 * What the console may change. Nothing here names a file, a folder, a database, a password or another server, and
 * nothing switches a protection off: those stay with whoever can log in to the server. ADAM's config.ini.dist
 * describes each one.
 */
const EDITABLE = [
    'url'                              => ['section' => 'configuration', 'pattern' => '~\Ahttps://[a-z0-9-]+(\.[a-z0-9-]+)+/\z~',
                                           'help' => 'The address ADAM uses in every link it makes. Starts with https:// and ends with a slash.'],
    'settings[external_url]'           => ['section' => 'settings', 'pattern' => '~\Ahttps://[a-z0-9-]+(\.[a-z0-9-]+)+/\z~',
                                           'help' => 'The address families and staff use. Starts with https:// and ends with a slash.'],
    'loglevel'                         => ['section' => 'configuration', 'choices' => ['1', '2', '3', '4', '5'],
                                           'help' => 'The lowest severity that is logged: 1 debug, 2 info, 3 notice (usual), 4 warning, 5 error.'],
    'memoryLimit'                      => ['section' => 'configuration', 'choices' => ['536870912', '1073741824', '2147483648', '4294967296'],
                                           'help' => 'The most memory, in bytes, that a heavy job may use. 1073741824 is 1 GiB (usual).'],
    'discovery_cache'                  => ['section' => 'configuration', 'choices' => YES_NO,
                                           'help' => 'Uses the compiled caches of menus, privileges and report templates. Usually yes.'],
    'privilegeDebug'                   => ['section' => 'configuration', 'choices' => YES_NO,
                                           'help' => 'Lists at the foot of each page the privileges it checked. Usually no.'],
    'securityAudit'                    => ['section' => 'configuration', 'choices' => YES_NO,
                                           'help' => 'Logs every privilege check. Needs loglevel 1. Usually no.'],
    'ai_relay_timeout_hours'           => ['section' => 'configuration', 'pattern' => '~\A[1-9][0-9]{0,2}\z~',
                                           'help' => 'Hours an AI relay request may wait for its answer. Usually 24.'],
    'verification_prefix'              => ['section' => 'configuration', 'pattern' => '~\A[A-Z]{3}\z~',
                                           'help' => 'The three capital letters the verification service issued to the school.'],
    'settings[3party_wkhtmltopdf_arg]' => ['section' => 'settings', 'pattern' => '~\A[A-Za-z0-9 .-]{1,200}\z~',
                                           'help' => 'Extra options for wkhtmltopdf, such as --zoom 1.25.'],
];

/*
 * Settings whose value may leave the server. Everything else is reported as set or empty, so a password under a name
 * nobody thought of stays here.
 */
const SHOWN = [
    'db_host', 'db_name', 'db_secure', 'installdir', 'env', 'updateUrl', 'verification_url', 'sandbox_source',
    'disable2fa', 'hide_all_banners', 'keyring_primary', 'install_token_file', 'ai_allow_private_endpoints',
    'settings[dir_temp]', 'settings[cron_backup_location]', 'settings[docrep_location]', 'settings[3party_wkhtmltopdf]',
];
const SHOWN_PATTERN = '~\Astorage\[(disks\.[a-z0-9_-]+\.(adapter|root|bucket|region|pathstyle)|[a-z0-9_-]+\.write)\]\z~';

/** Ends with a message on standard error. The message never holds a value from the file. */
function fail (string $message): never
{
    fwrite (STDERR, "school-config: $message\n");
    exit (1);
}

/**
 * The file's settings as one flat list, keys without spaces: settings [ dir_temp ] becomes settings[dir_temp].
 *
 * @return array<string,string>
 */
function readConfig (string $file, int $mode): array
{
    // PHP's own warning can quote the line it stopped at, which may be a password.
    $parsed = @parse_ini_file ($file, false, $mode);
    if ($parsed === false)
    {
        fail ('PHP cannot read ' . basename ($file) . '.');
    }

    $settings = [];
    foreach ($parsed as $name => $value)
    {
        $name = trim ((string) $name);
        if (!is_array ($value))
        {
            $settings[$name] = trim ((string) $value);
            continue;
        }
        foreach ($value as $key => $item)
        {
            $settings[$name . '[' . trim ((string) $key) . ']'] = is_array ($item) ? '' : trim ((string) $item);
        }
    }
    return $settings;
}

function mayShow (string $key, string $value): bool
{
    // user:password@host in an address.
    if (str_contains ($value, '@'))
    {
        return false;
    }
    return isset (EDITABLE[$key]) || in_array ($key, SHOWN, true) || preg_match (SHOWN_PATTERN, $key) === 1;
}

function show (string $file): void
{
    // Raw shows yes and no as they are written, but accepts lines that stop ADAM, so read it as ADAM does first.
    readConfig ($file, INI_SCANNER_NORMAL);
    $settings = [];
    $current  = readConfig ($file, INI_SCANNER_RAW);
    foreach ($current as $key => $value)
    {
        $shown      = mayShow ($key, $value);
        $settings[] = ['key'   => $key,
                       'state' => $value === '' ? 'empty' : ($shown ? 'shown' : 'set'),
                       'value' => $shown ? $value : null];
    }

    $editable = [];
    foreach (EDITABLE as $key => $rule)
    {
        $value      = $current[$key] ?? null;
        $editable[] = ['key'     => $key,
                       'value'   => $value !== null && mayShow ($key, $value) ? $value : null,
                       'choices' => $rule['choices'] ?? [],
                       'help'    => $rule['help']];
    }

    echo json_encode (['protocol' => PROTOCOL, 'config' => basename ($file), 'settings' => $settings, 'editable' => $editable],
                      JSON_THROW_ON_ERROR | JSON_INVALID_UTF8_SUBSTITUTE | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE), "\n";
}

function validate (string $key, string $value): void
{
    $rule = EDITABLE[$key] ?? fail ('the console may not change that setting. Change it on the server.');
    $good = isset ($rule['choices'])
            ? in_array ($value, $rule['choices'], true)
            : preg_match ($rule['pattern'], $value) === 1;
    if (!$good)
    {
        fail ("that value is not allowed for $key. {$rule['help']}");
    }
    echo $rule['section'], "\n";
}

/** Reads both files as ADAM does, so what is compared is what ADAM will see. */
function check (string $old, string $new, string $key, string $value): void
{
    $before = readConfig ($old, INI_SCANNER_NORMAL);
    $after  = readConfig ($new, INI_SCANNER_NORMAL);
    if (($after[$key] ?? null) !== $value)
    {
        fail ("$key does not get that value. The file may set it more than once.");
    }
    unset ($before[$key], $after[$key]);
    if ($before !== $after)
    {
        fail ("another setting would change with $key.");
    }
}

$arguments = array_slice ($argv, 1);
match ([$arguments[0] ?? '', count ($arguments)])
{
    ['show', 2]     => show ($arguments[1]),
    ['validate', 2] => validate ($arguments[1], (string) stream_get_contents (STDIN)),
    ['check', 4]    => check ($arguments[1], $arguments[2], $arguments[3], (string) stream_get_contents (STDIN)),
    default         => fail ('usage: show <file> | validate <key> | check <old> <new> <key>'),
};
