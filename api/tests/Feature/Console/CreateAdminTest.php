<?php

use App\Models\Company;
use App\Models\User;
use App\Services\AuditLog;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Http;
use Tests\Support\LogCapture;

const CA_EMAIL = 'first.admin@portal.test';
const CA_PASSWORD = 'Correct-Horse-Battery-9';

/** Runs the command without a terminal and returns [exit code, output]. */
function caRun(array $args): array
{
    $code = Artisan::call('portal:create-admin', $args + ['--no-interaction' => true]);

    return [$code, Artisan::output()];
}

function caPrompted(string $password = CA_PASSWORD, ?string $confirmation = null, string $email = CA_EMAIL, string $name = 'First Admin', array $options = [])
{
    return test()->artisan('portal:create-admin', ['email' => $email, 'name' => $name] + $options)
        ->expectsQuestion('Password', $password)
        ->expectsQuestion('Confirm password', $confirmation ?? $password);
}

it('creates the admin from a hidden prompt: verified, active, role admin, no company, and the password never appears in the output', function () {
    caPrompted()->doesntExpectOutputToContain(CA_PASSWORD)->expectsOutputToContain('Administrator created.')->assertExitCode(0);

    $user = User::where('email', CA_EMAIL)->firstOrFail();
    expect($user->primaryRole())->toBe('admin')->and($user->company_id)->toBeNull()->and($user->active)->toBeTrue()
        ->and($user->email_verified_at)->not->toBeNull()->and($user->name)->toBe('First Admin')
        ->and($user->status())->toBe('active')->and(Hash::check(CA_PASSWORD, $user->password))->toBeTrue();
});

it('lets the new admin sign in over the API with the chosen password', function () {
    caPrompted()->assertExitCode(0);

    $this->postJson('/api/v1/auth/login', ['email' => CA_EMAIL, 'password' => CA_PASSWORD])
        ->assertOk()->assertJsonPath('data.role', 'admin')->assertJsonPath('data.company', null)->assertJsonPath('data.email', CA_EMAIL);
});

it('--generate creates a strong password of at least 20 characters, printed once, that works', function () {
    [$code, $output] = caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true]);

    expect($code)->toBe(0)->and(preg_match('/: (\S+)\s*$/', $output, $m))->toBe(1);
    $password = $m[1];
    expect(strlen($password))->toBeGreaterThanOrEqual(20)->and(substr_count($output, $password))->toBe(1)
        ->and(Hash::check($password, User::where('email', CA_EMAIL)->value('password')))->toBeTrue();

    $this->postJson('/api/v1/auth/login', ['email' => CA_EMAIL, 'password' => $password])->assertOk()->assertJsonPath('data.role', 'admin');
});

it('lowercases and trims the email', function () {
    caRun(['email' => '  First.Admin@Portal.TEST ', 'name' => ' First Admin ', '--generate' => true]);

    expect(User::where('email', CA_EMAIL)->value('name'))->toBe('First Admin');
});

it('refuses a duplicate email (case-insensitive) and writes nothing', function () {
    makeUser('customer', null, ['email' => CA_EMAIL]);

    [$code, $output] = caRun(['email' => strtoupper(CA_EMAIL), 'name' => 'Dup', '--generate' => true]);

    expect($code)->toBe(1)->and($output)->toContain('This email is already in use.')
        ->and(User::count())->toBe(1)->and(auditLogRows('user.admin_created'))->toBe([]);
});

it('refuses when an active admin exists, and --force creates another one', function () {
    $existing = makeUser('admin');

    [$code, $output] = caRun(['email' => CA_EMAIL, 'name' => 'Second', '--generate' => true]);
    expect($code)->toBe(1)->and($output)->toContain('--force')->and(User::where('email', CA_EMAIL)->exists())->toBeFalse();

    [$code] = caRun(['email' => CA_EMAIL, 'name' => 'Second', '--generate' => true, '--force' => true]);
    expect($code)->toBe(0)->and(User::role('admin')->count())->toBe(2)->and($existing->fresh()->active)->toBeTrue();
});

it('does not count an inactive admin or a pending admin invitation as an existing admin', function () {
    makeUser('admin', null, ['active' => false]);
    makeUser('admin', null, ['invited_at' => now(), 'invitation_accepted_at' => null]);

    expect(caRun(['email' => CA_EMAIL, 'name' => 'First', '--generate' => true])[0])->toBe(0);
});

it('does not count customers or staff as admins', function () {
    makeUser('customer');
    makeUser('staff');

    expect(caRun(['email' => CA_EMAIL, 'name' => 'First', '--generate' => true])[0])->toBe(0);
});

it('refuses a non-interactive run without --generate and never reads a password from anywhere else', function () {
    [$code, $output] = caRun(['email' => CA_EMAIL, 'name' => 'First Admin']);

    expect($code)->toBe(1)->and($output)->toContain('--generate')->and(User::count())->toBe(0);
    expect(Artisan::all()['portal:create-admin']->getDefinition()->hasOption('password'))->toBeFalse()
        ->and(Artisan::all()['portal:create-admin']->getDefinition()->hasArgument('password'))->toBeFalse();
});

it('rejects invalid emails and names with exit 1 and no user', function (string $email, string $name) {
    [$code, $output] = caRun(['email' => $email, 'name' => $name, '--generate' => true]);

    expect($code)->toBe(1)->and($output)->not->toContain('Administrator created.')->and(User::count())->toBe(0)->and(auditLogRows())->toBe([]);
})->with([
    'not an email' => ['not-an-email', 'Name'],
    'empty email' => ['', 'Name'],
    'too long email' => [str_repeat('a', 250).'@x.test', 'Name'],
    'empty name' => [CA_EMAIL, ''],
    'blank name' => [CA_EMAIL, '   '],
    'name too long' => [CA_EMAIL, str_repeat('n', 256)],
    'NUL in name' => [CA_EMAIL, "Na\0me"],
    'newline in name' => [CA_EMAIL, "Na\nme"],
    'escape in name' => [CA_EMAIL, "Na\x1bme"],
    'zero width in name' => [CA_EMAIL, "Na\u{200B}me"],
    'bidi override in name' => [CA_EMAIL, "Na\u{202E}me"],
]);

it('rejects a weak password, a mismatching confirmation and an empty one', function (string $password, ?string $confirmation) {
    caPrompted($password, $confirmation)->doesntExpectOutputToContain($password === '' ? 'Administrator created.' : $password)->assertExitCode(1);

    expect(User::count())->toBe(0)->and(auditLogRows())->toBe([]);
})->with([
    'too short' => ['short-1', null],
    'too long' => [str_repeat('a', 256), null],
    'mismatch' => [CA_PASSWORD, CA_PASSWORD.'x'],
    'empty' => ['', null],
]);

it('refuses a password found in a breach, like the app does, when the check is on', function () {
    config(['portal.password_breach_check' => true]);
    $hash = strtoupper(sha1('Passw0rd-Pwned-123'));
    Http::fake(['api.pwnedpasswords.com/*' => Http::response('0018A45C4D1DEF81644B54AB7F969B88D65:1'."\r\n".substr($hash, 5).":5000\r\n")]);

    caPrompted('Passw0rd-Pwned-123')->assertExitCode(1);

    expect(User::count())->toBe(0);
});

it('writes exactly one audit row: system actor, subject the new user, no password or secret anywhere', function () {
    caPrompted()->assertExitCode(0);

    $user = User::where('email', CA_EMAIL)->firstOrFail();
    $row = auditLogOne('user.admin_created');

    expect($row['actor_user_id'])->toBeNull()->and($row['actor_role'])->toBe('system')->and($row['subject_type'])->toBe('user')
        ->and($row['subject_id'])->toBe((string) $user->id)->and($row['subject_label'])->toBe(CA_EMAIL)->and($row['company_id'])->toBeNull()
        ->and($row['changes'])->toEqual(['before' => [], 'after' => ['name' => 'First Admin', 'role' => 'admin', 'company_id' => null, 'active' => true]])
        ->and($row['metadata'])->toBe([])
        ->and(count(auditLogRows()))->toBe(1)
        ->and(json_encode($row))->not->toContain(CA_PASSWORD)->not->toContain($user->password);
    expect(AuditLog::ACTIONS)->toContain('user.admin_created');
});

it('the admin audit viewer shows the row and accepts the action filter', function () {
    caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true]);
    $admin = User::where('email', CA_EMAIL)->firstOrFail();

    loginAs($admin)->getJson('/api/v1/admin/audit-log?action=user.admin_created')
        ->assertOk()->assertJsonCount(1, 'data')->assertJsonPath('data.0.actor', null)->assertJsonPath('data.0.action', 'user.admin_created');
});

it('does not log the password', function () {
    $logs = LogCapture::start();

    [, $output] = caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true]);
    preg_match('/: (\S+)\s*$/', $output, $m);

    expect(LogCapture::text($logs))->not->toContain($m[1])->not->toContain(CA_PASSWORD);
});

it('rolls the user back when the audit row cannot be written', function () {
    DB::listen(fn ($query) => str_contains($query->sql, 'into "audit_log"') ? throw new RuntimeException('audit down') : null);

    expect(fn () => caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true]))->toThrow(RuntimeException::class, 'audit down');

    expect(User::where('email', CA_EMAIL)->exists())->toBeFalse()->and(DB::table('model_has_roles')->count())->toBe(0);
});

it('can be run twice: the second run is refused and changes nothing', function () {
    expect(caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true])[0])->toBe(0);
    $hash = User::where('email', CA_EMAIL)->value('password');

    expect(caRun(['email' => CA_EMAIL, 'name' => 'Other', '--generate' => true])[0])->toBe(1);

    expect(User::count())->toBe(1)->and(User::where('email', CA_EMAIL)->value('password'))->toBe($hash)->and(count(auditLogRows('user.admin_created')))->toBe(1);
});

it('never gives the admin a company', function () {
    Company::factory()->create();

    caRun(['email' => CA_EMAIL, 'name' => 'First Admin', '--generate' => true]);

    expect(User::where('email', CA_EMAIL)->value('company_id'))->toBeNull();
});
