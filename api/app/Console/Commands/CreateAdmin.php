<?php

namespace App\Console\Commands;

use App\Models\User;
use App\Services\AuditLog;
use App\Services\UserAdmin;
use App\Support\InputRules;
use App\Support\PasswordPolicy;
use Closure;
use Illuminate\Console\Command;
use Illuminate\Database\UniqueConstraintViolationException;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Validator;
use Illuminate\Support\Str;

/**
 * Creates the FIRST administrator of a fresh installation (invitations need an admin). Works in every environment.
 * The password is never an argument or an environment variable: a hidden prompt (twice) or --generate, which prints it once.
 */
class CreateAdmin extends Command
{
    protected $signature = 'portal:create-admin {email : Sign-in address} {name : Display name} {--generate : Create a random password and print it once} {--force : Create another admin although an active one exists}';

    protected $description = 'Create an administrator account (verified, active, no company)';

    public function handle(): int
    {
        $generate = (bool) $this->option('generate');

        if (! $generate && ! $this->input->isInteractive()) {
            $this->error('No terminal to ask for a password. Run interactively, or pass --generate.');

            return self::FAILURE;
        }

        if (! $this->option('force') && $this->activeAdminExists()) {
            $this->error('An active administrator already exists. Use --force to create another one.');

            return self::FAILURE;
        }

        $email = mb_strtolower(trim((string) $this->argument('email')));
        $name = trim((string) $this->argument('name'));

        $invalid = $this->check(['email' => $email, 'name' => $name], [
            'name' => ['bail', 'required', 'string', 'min:1', 'max:255', InputRules::line()],
            // Same rules as POST /admin/users (invite).
            'email' => ['bail', 'required', 'string', 'email', 'max:255', fn (string $a, mixed $v, Closure $fail) => User::whereRaw('lower(email) = ?', [$v])->exists()
                ? $fail('This email is already in use.') : null],
        ]);
        if ($invalid) {
            return self::FAILURE;
        }

        $password = $generate ? Str::password(24, symbols: false) : (string) $this->secret('Password');
        $confirmation = $generate ? $password : (string) $this->secret('Confirm password');

        if ($this->check(['password' => $password, 'password_confirmation' => $confirmation], ['password' => ['bail', 'required', 'string', 'confirmed', PasswordPolicy::rule()]])) {
            return self::FAILURE;
        }

        try {
            $created = DB::transaction(function () use ($email, $name, $password) {
                // The same lock the last-admin rules take: two runs cannot both pass the check below.
                DB::select('select pg_advisory_xact_lock('.(int) UserAdmin::ADMIN_SET_LOCK.')');

                if (! $this->option('force') && $this->activeAdminExists()) {
                    return false;
                }

                // provision() is firstOrNew: without this a user invited since the check above would be overwritten (password, role).
                if (User::whereRaw('lower(email) = ?', [$email])->exists()) {
                    return 'email';
                }

                $user = User::provision('admin', $email, ['name' => $name, 'password' => $password, 'email_verified_at' => now(), 'active' => true]);

                // No actor: a system row. The password is not on the audit allowlist and is not passed.
                AuditLog::record('user.admin_created', 'user', (string) $user->id, $user->email, null, [], ['name' => $name, 'role' => 'admin', 'company_id' => null, 'active' => true]);

                return true;
            });
        } catch (UniqueConstraintViolationException) {
            $this->error('This email is already in use.');

            return self::FAILURE;
        }

        if ($created === 'email') {
            $this->error('This email is already in use.');

            return self::FAILURE;
        }

        if (! $created) {
            $this->error('An active administrator already exists. Use --force to create another one.');

            return self::FAILURE;
        }

        $this->info('Administrator created.');
        $generate && $this->line("Password (shown once, store it now): {$password}");

        return self::SUCCESS;
    }

    /** @param  array<string, mixed>  $data
     * @param  array<string, list<mixed>>  $rules
     * @return bool true when invalid (the messages are printed; they never contain a value)
     */
    private function check(array $data, array $rules): bool
    {
        $validator = Validator::make($data, $rules);
        array_map(fn (string $message) => $this->error($message), $validator->errors()->all());

        return $validator->fails();
    }

    /** Active and not a pending invitation: the same set the last-admin rule counts. */
    private function activeAdminExists(): bool
    {
        return User::role('admin')->where('active', true)->whereRaw('not (invited_at is not null and invitation_accepted_at is null)')->exists();
    }
}
