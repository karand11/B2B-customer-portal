<?php

use App\Providers\AppServiceProvider;
use Illuminate\Database\Console\Migrations\FreshCommand;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;

/**
 * migrate:fresh / refresh / reset / rollback and db:wipe drop or undo every table. They must refuse in every environment the
 * production guard covers (ProductionGuard::applies(): anything except local, testing and loadtest, so `staging` and a typo such as
 * `prod` too). The refusal happens before any SQL runs, so the refusal tests cannot touch the test database.
 */
afterEach(function () {
    DB::prohibitDestructiveCommands(false);
});

function bootIn(string $environment): void
{
    app()['env'] = $environment;
    DB::prohibitDestructiveCommands(false);
    (new AppServiceProvider(app()))->boot();
}

function prohibited(): bool
{
    return (new ReflectionClass(FreshCommand::class))->getStaticPropertyValue('prohibitedFromRunning');
}

it('refuses every destructive command in production-like environments', function (string $environment, string $command) {
    bootIn($environment);
    $tables = DB::table('migrations')->count();

    expect(Artisan::call($command, ['--force' => true]))->not->toBe(0)
        ->and(Artisan::output())->toContain('prohibited')
        ->and(DB::table('migrations')->count())->toBe($tables);
})->with(['production', 'staging', 'prod', 'Live'])
    ->with(['migrate:fresh', 'migrate:refresh', 'migrate:reset', 'migrate:rollback', 'db:wipe']);

it('stays available in local, testing and loadtest', function (string $environment) {
    bootIn($environment);

    expect(prohibited())->toBeFalse();
})->with(['local', 'testing', 'loadtest']);

it('does not block the forward migration that deploy.sh runs', function () {
    bootIn('production');

    expect(prohibited())->toBeTrue()
        ->and(Artisan::call('migrate', ['--force' => true, '--pretend' => true]))->toBe(0);
});
