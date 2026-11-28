<?php

use App\Models\Category;
use Illuminate\Support\Facades\DB;
use Spatie\Permission\Models\Role;

it('seeds only roles and categories in production: no users, companies, products or orders', function () {
    $this->app['env'] = 'production';
    expect(app()->environment('local', 'testing'))->toBeFalse();

    $this->artisan('db:seed', ['--force' => true])->assertExitCode(0);

    expect(Role::pluck('name')->sort()->values()->all())->toBe(['admin', 'customer', 'staff'])->and(Category::count())->toBeGreaterThan(0);

    foreach (['users', 'companies', 'products', 'orders', 'order_items', 'quote_requests', 'invoices', 'cart_items', 'model_has_roles', 'audit_log'] as $table) {
        expect(DB::table($table)->count())->toBe(0, "table {$table}");
    }
});

it('is idempotent in production: a second seed changes nothing', function () {
    $this->app['env'] = 'production';

    $this->artisan('db:seed', ['--force' => true])->assertExitCode(0);
    [$roles, $categories] = [Role::count(), Category::count()];
    $this->artisan('db:seed', ['--force' => true])->assertExitCode(0);

    expect(Role::count())->toBe($roles)->and(Category::count())->toBe($categories);
});
