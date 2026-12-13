#!/usr/bin/env perl
use Mojolicious::Lite -signatures;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File qw(path);
use Mojo::Util qw(secure_compare);
use Digest::SHA qw(sha256_hex);
use Time::Piece;
use Time::Seconds qw(ONE_DAY);

my $STATE_FILE     = app->home->child('countdown_state.json');
my $BASE_DAYS      = 21;
my $EXTEND_DAYS    = 7;
my $MAX_EXTENSIONS = 3;
my $MAX_COUNTDOWNS = 5;

# Load secrets and admin credentials from app.conf (fallback for local dev)
my $config = plugin 'Config' => {
    file    => app->home->child('app.conf'),
    default => {
        secrets    => ['change-me-in-production-app-conf'],
        admin_salt => '',
        admin_hash => '',
    },
};
app->secrets($config->{secrets});

# Harden session cookies (requires HTTPS / MOJO_REVERSE_PROXY=1 in production)
app->sessions->cookie_name('sgleed_countdown');
app->sessions->secure(1) if app->mode eq 'production';
app->sessions->samesite('Lax');

sub today_midnight () {
    my $now = localtime;
    return Time::Piece->strptime($now->ymd, '%Y-%m-%d');
}

sub make_id () {
    return sprintf('%x%04x', time, int(rand(0xffff)));
}

sub save_state ($state) {
    my $tmp = path("$STATE_FILE.tmp.$$");
    $tmp->spew(encode_json($state));
    rename($tmp, $STATE_FILE) or die "Failed to replace state file: $!";
}

sub load_state () {
    if (-e $STATE_FILE) {
        my $raw  = $STATE_FILE->slurp;
        my $data = eval { decode_json($raw) };
        if ($data && ref($data) eq 'HASH') {
            # Migrate legacy single-countdown JSON structure automatically
            if (exists $data->{start_date} && !exists $data->{countdowns}) {
                my $migrated = {
                    countdowns => [
                        {
                            id         => make_id(),
                            name       => 'Primary Countdown',
                            base_days  => $BASE_DAYS,
                            start_date => $data->{start_date},
                            extensions => $data->{extensions} // 0,
                            completed  => $data->{completed}  // 0,
                        }
                    ]
                };
                save_state($migrated);
                return $migrated;
            }
            if (ref($data->{countdowns}) eq 'ARRAY') {
                return $data;
            }
        }
    }

    my $initial = {
        countdowns => [
            {
                id         => make_id(),
                name       => 'Primary Countdown',
                base_days  => $BASE_DAYS,
                start_date => today_midnight()->ymd,
                extensions => 0,
                completed  => 0,
            }
        ]
    };
    save_state($initial);
    return $initial;
}

sub find_countdown ($state, $id) {
    for my $item (@{$state->{countdowns}}) {
        return $item if $item->{id} eq $id;
    }
    return undef;
}

sub compute_metrics ($item) {
    my $start = Time::Piece->strptime($item->{start_date}, '%Y-%m-%d');
    my $today = today_midnight();

    my $days_passed = int(($today - $start) / ONE_DAY);
    $days_passed = 0 if $days_passed < 0;

    my $base_days         = $item->{base_days} // $BASE_DAYS;
    my $total_target_days = $base_days + ($item->{extensions} * $EXTEND_DAYS);
    my $days_remaining    = $total_target_days - $days_passed;
    $days_remaining       = 0 if $days_remaining < 0;

    my $is_due       = ($days_passed >= $total_target_days);
    my $can_extend   = ($item->{extensions} < $MAX_EXTENSIONS);
    my $hard_stopped = ($is_due && !$can_extend && !$item->{completed});

    return {
        id                => $item->{id},
        name              => $item->{name},
        start_date        => $start->ymd,
        current_date      => $today->ymd,
        days_passed       => $days_passed,
        days_remaining    => $days_remaining,
        base_days         => $base_days,
        total_target_days => $total_target_days,
        extensions_used   => $item->{extensions},
        max_extensions    => $MAX_EXTENSIONS,
        completed         => $item->{completed},
        is_due            => $is_due,
        can_extend        => $can_extend,
        hard_stopped      => $hard_stopped,
    };
}

helper is_admin => sub ($c) {
    return $c->session('is_admin') ? 1 : 0;
};

# Public read-only dashboard
get '/' => sub ($c) {
    my $state      = load_state();
    my @countdowns = map { compute_metrics($_) } @{$state->{countdowns}};
    $c->render(
        template       => 'index',
        countdowns     => \@countdowns,
        count          => scalar(@countdowns),
        max_countdowns => $MAX_COUNTDOWNS,
        notice         => $c->flash('notice'),
    );
};

# Admin login / logout routes
get '/login' => sub ($c) {
    return $c->redirect_to('/manage') if $c->is_admin;
    $c->render(template => 'login', error => $c->flash('error'));
};

post '/login' => sub ($c) {
    if ($c->validation->csrf_protect->has_error('csrf_token')) {
        $c->render(text => 'Bad CSRF token', status => 403);
        return;
    }

    my $password = $c->param('password') // '';
    my $salt     = $c->app->config->{admin_salt} // '';
    my $expected = $c->app->config->{admin_hash} // '';
    my $actual   = sha256_hex($salt . $password);

    if ($expected ne '' && secure_compare($actual, $expected)) {
        $c->session(is_admin => 1, expiration => 2592000); # 30 days
        return $c->redirect_to('/manage');
    }

    $c->flash(error => 'Invalid password.');
    $c->redirect_to('/login');
};

post '/logout' => sub ($c) {
    if ($c->validation->csrf_protect->has_error('csrf_token')) {
        $c->render(text => 'Bad CSRF token', status => 403);
        return;
    }
    $c->session(expires => 1);
    $c->redirect_to('/');
};

# Protected admin routes (requires logged-in session + CSRF token on POST)
my $admin = under sub ($c) {
    if (!$c->is_admin) {
        $c->redirect_to('/login');
        return undef;
    }
    if ($c->req->method eq 'POST') {
        if ($c->validation->csrf_protect->has_error('csrf_token')) {
            $c->render(text => 'Bad CSRF token', status => 403);
            return undef;
        }
    }
    return 1;
};

$admin->get('/manage' => sub ($c) {
    my $state      = load_state();
    my @countdowns = map { compute_metrics($_) } @{$state->{countdowns}};
    $c->render(
        template       => 'manage',
        countdowns     => \@countdowns,
        count          => scalar(@countdowns),
        max_countdowns => $MAX_COUNTDOWNS,
        error          => $c->flash('error'),
        notice         => $c->flash('notice'),
    );
});

$admin->post('/add' => sub ($c) {
    my $state = load_state();
    my $name  = $c->param('name') // '';
    my $days  = $c->param('days') // $BASE_DAYS;
    $name =~ s/\A\s+|\s+\z//g;

    if (@{$state->{countdowns}} >= $MAX_COUNTDOWNS) {
        $c->flash(error => "Maximum of $MAX_COUNTDOWNS countdowns reached.");
        return $c->redirect_to('/manage');
    }

    if ($name eq '' || length($name) > 60) {
        $c->flash(error => 'Please enter a countdown name between 1 and 60 characters.');
        return $c->redirect_to('/manage');
    }

    if ($days !~ /\A\d+\z/ || $days < 1 || $days > 365) {
        $c->flash(error => 'Duration must be between 1 and 365 days.');
        return $c->redirect_to('/manage');
    }

    for my $existing (@{$state->{countdowns}}) {
        if (lc($existing->{name}) eq lc($name)) {
            $c->flash(error => "A countdown named \"$name\" already exists.");
            return $c->redirect_to('/manage');
        }
    }

    push @{$state->{countdowns}}, {
        id         => make_id(),
        name       => $name,
        base_days  => int($days),
        start_date => today_midnight()->ymd,
        extensions => 0,
        completed  => 0,
    };
    save_state($state);

    $c->flash(notice => "Added \"$name\" ($days days).");
    $c->redirect_to('/');
});

$admin->post('/rename/:id' => sub ($c) {
    my $id    = $c->param('id');
    my $state = load_state();
    my $item  = find_countdown($state, $id);

    if (!$item) {
        $c->flash(error => 'Countdown not found.');
        return $c->redirect_to('/manage');
    }

    my $new_name = $c->param('name') // '';
    $new_name =~ s/\A\s+|\s+\z//g;

    if ($new_name eq '' || length($new_name) > 60) {
        $c->flash(error => 'Please enter a countdown name between 1 and 60 characters.');
        return $c->redirect_to('/manage');
    }

    for my $existing (@{$state->{countdowns}}) {
        next if $existing->{id} eq $id;
        if (lc($existing->{name}) eq lc($new_name)) {
            $c->flash(error => "A countdown named \"$new_name\" already exists.");
            return $c->redirect_to('/manage');
        }
    }

    my $old_name  = $item->{name};
    $item->{name} = $new_name;
    save_state($state);

    $c->flash(notice => "Renamed \"$old_name\" to \"$new_name\".");
    $c->redirect_to('/manage');
});

$admin->post('/remove/:id' => sub ($c) {
    my $id     = $c->param('id');
    my $state  = load_state();
    my $before = scalar(@{$state->{countdowns}});
    @{$state->{countdowns}} = grep { $_->{id} ne $id } @{$state->{countdowns}};

    if (scalar(@{$state->{countdowns}}) < $before) {
        save_state($state);
        $c->flash(notice => 'Countdown removed.');
    }
    $c->redirect_to('/manage');
});

$admin->post('/complete/:id' => sub ($c) {
    my $state = load_state();
    if (my $item = find_countdown($state, $c->param('id'))) {
        my $metrics = compute_metrics($item);
        if ($metrics->{is_due} && !$metrics->{hard_stopped}) {
            $item->{completed} = 1;
            save_state($state);
        }
    }
    $c->redirect_to('/');
});

$admin->post('/extend/:id' => sub ($c) {
    my $state = load_state();
    if (my $item = find_countdown($state, $c->param('id'))) {
        my $metrics = compute_metrics($item);
        if ($metrics->{is_due} && $metrics->{can_extend} && !$item->{completed}) {
            $item->{extensions} += 1;
            save_state($state);
        }
    }
    $c->redirect_to('/');
});

$admin->post('/reset/:id' => sub ($c) {
    my $state = load_state();
    if (my $item = find_countdown($state, $c->param('id'))) {
        $item->{start_date} = today_midnight()->ymd;
        $item->{extensions} = 0;
        $item->{completed}  = 0;
        save_state($state);
    }
    $c->redirect_to('/');
});

app->start;

__DATA__

@@ layouts/default.html.ep
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title><%= title %></title>
  <style>
    *, *::before, *::after { box-sizing: border-box; }
    body {
      font-family: system-ui, -apple-system, sans-serif;
      max-width: 960px;
      margin: 2.5rem auto;
      padding: 0 1rem;
      color: #1a1a1a;
      background: #f6f8fa;
    }
    .topbar {
      display: flex;
      justify-content: space-between;
      align-items: center;
      gap: 1rem;
      margin-bottom: 1.5rem;
      flex-wrap: wrap;
    }
    h1 { margin: 0; font-size: 1.5rem; }
    h2 { margin: 0 0 0.75rem; font-size: 1.15rem; word-break: break-word; }
    .nav-link {
      display: inline-block;
      padding: 0.5rem 0.9rem;
      background: #fff;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      color: #0969da;
      text-decoration: none;
      font-weight: 600;
      font-size: 0.9rem;
    }
    .nav-link:hover { background: #f3f4f6; }
    .grid {
      display: grid;
      grid-template-columns: repeat(2, minmax(0, 1fr));
      gap: 1.25rem;
    }
    @media (max-width: 680px) {
      .grid { grid-template-columns: 1fr; }
    }
    @media (min-width: 681px) {
      .grid > .card:last-child:nth-child(odd) {
        grid-column: 1 / -1;
        max-width: calc(50% - 0.625rem);
        width: 100%;
        justify-self: center;
      }
    }
    .card {
      background: #fff;
      border: 1px solid #d0d7de;
      border-radius: 10px;
      padding: 1.35rem;
      box-shadow: 0 1px 3px rgba(0, 0, 0, 0.04);
      display: flex;
      flex-direction: column;
      justify-content: space-between;
    }
    .stats { list-style: none; padding: 0; margin: 0 0 1rem; }
    .stats li {
      display: flex;
      justify-content: space-between;
      padding: 0.45rem 0;
      border-bottom: 1px solid #eaeef2;
      font-size: 0.95rem;
    }
    .stats li:last-child { border-bottom: none; }
    .banner {
      padding: 0.65rem 0.85rem;
      border-radius: 6px;
      font-weight: 600;
      font-size: 0.9rem;
      margin-bottom: 0.75rem;
    }
    .banner-done { background: #dafbe1; color: #1a7f37; }
    .banner-stop { background: #ffebe9; color: #cf222e; }
    .actions {
      display: flex;
      gap: 0.6rem;
      margin-bottom: 0.75rem;
      flex-wrap: wrap;
    }
    button {
      padding: 0.55rem 1rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.9rem;
      cursor: pointer;
      font-weight: 600;
    }
    .btn-complete { background: #1f883d; color: #fff; border-color: #1f883d; }
    .btn-extend   { background: #0969da; color: #fff; border-color: #0969da; }
    .btn-reset    { background: #f6f8fa; color: #57606a; width: 100%; }
    .btn-danger   { background: #cf222e; color: #fff; border-color: #cf222e; font-size: 0.85rem; padding: 0.35rem 0.75rem; }
    .btn-save     { background: #0969da; color: #fff; border-color: #0969da; font-size: 0.85rem; padding: 0.35rem 0.75rem; }
    .card-footer  { margin-top: 0.75rem; }
    .manage-box   { max-width: 640px; margin: 0 auto; }
    .form-row     { display: flex; gap: 0.6rem; margin-top: 0.75rem; flex-wrap: wrap; }
    .form-row input[type="text"],
    .form-row input[type="password"] {
      flex: 1;
      min-width: 180px;
      padding: 0.55rem 0.75rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.95rem;
    }
    .form-row input[type="number"] {
      width: 110px;
      padding: 0.55rem 0.75rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.95rem;
    }
    .manage-list { list-style: none; padding: 0; margin: 0; }
    .manage-list li {
      display: flex;
      justify-content: space-between;
      align-items: center;
      gap: 0.75rem;
      padding: 0.75rem 0;
      border-bottom: 1px solid #eaeef2;
      flex-wrap: wrap;
    }
    .manage-list li:last-child { border-bottom: none; }
    .manage-actions {
      display: flex;
      align-items: center;
      gap: 0.5rem;
      flex-wrap: wrap;
    }
    .rename-form {
      display: flex;
      gap: 0.4rem;
    }
    .rename-form input[type="text"] {
      padding: 0.35rem 0.6rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.88rem;
      width: 185px;
    }
    .empty-state {
      text-align: center;
      padding: 2.5rem 1rem;
      background: #fff;
      border: 1px solid #d0d7de;
      border-radius: 10px;
    }
  </style>
</head>
<body>
  <%= content %>
</body>
</html>

@@ index.html.ep
% layout 'default';
% title 'Countdown Tracker';
<div class="topbar">
  <h1>Countdown Tracker (<%= $count %> / <%= $max_countdowns %>)</h1>
  % if (is_admin) {
    <div class="manage-actions">
      <a href="/manage" class="nav-link">Manage Countdowns</a>
      <form method="post" action="/logout">
        %= csrf_field
        <button type="submit" class="btn-reset" style="width: auto;">Logout</button>
      </form>
    </div>
  % } else {
    <a href="/login" class="nav-link">Admin Login</a>
  % }
</div>

% if (my $notice = stash('notice')) {
  <div class="banner banner-done" style="margin-bottom: 1rem;"><%= $notice %></div>
% }

% if (!@$countdowns) {
  <div class="empty-state">
    <p>No active countdowns yet.</p>
    % if (is_admin) {
      <a href="/manage" class="nav-link">Create your first countdown</a>
    % }
  </div>
% } else {
  <div class="grid">
    % for my $item (@$countdowns) {
      <div class="card">
        <div>
          <h2><%= $item->{name} %></h2>
          <ul class="stats">
            <li><span>Start Date</span> <strong><%= $item->{start_date} %></strong></li>
            <li><span>Current Date</span> <strong><%= $item->{current_date} %></strong></li>
            <li><span>Days Passed</span> <strong><%= $item->{days_passed} %> / <%= $item->{total_target_days} %></strong></li>
            <li><span>Days Remaining</span> <strong><%= $item->{days_remaining} %></strong></li>
            <li><span>Extensions Used</span> <strong><%= $item->{extensions_used} %> / <%= $item->{max_extensions} %></strong></li>
          </ul>

          % if ($item->{completed}) {
            <div class="banner banner-done">Countdown completed and stopped.</div>
          % } elsif ($item->{hard_stopped}) {
            <div class="banner banner-stop">Final extension reached (3 of 3). Countdown stopped.</div>
          % } elsif ($item->{is_due}) {
            <p><strong>Time is up!</strong> Mark as completed or extend by 1 week.</p>
            % if (is_admin) {
              <div class="actions">
                <form method="post" action="/complete/<%= $item->{id} %>">
                  %= csrf_field
                  <button type="submit" class="btn-complete">Completed</button>
                </form>
                % if ($item->{can_extend}) {
                  <form method="post" action="/extend/<%= $item->{id} %>">
                    %= csrf_field
                    <button type="submit" class="btn-extend">Extend (+1 Week)</button>
                  </form>
                % }
              </div>
            % }
          % } else {
            <p>Countdown active — check back daily.</p>
          % }
        </div>

        % if (is_admin) {
          <div class="card-footer">
            <form method="post" action="/reset/<%= $item->{id} %>" onsubmit="return confirm('Reset timer for &quot;<%= $item->{name} %>&quot; back to Day 0?');">
              %= csrf_field
              <button type="submit" class="btn-reset">Reset Timer</button>
            </form>
          </div>
        % }
      </div>
    % }
  </div>
% }

@@ login.html.ep
% layout 'default';
% title 'Admin Login';
<div class="topbar">
  <h1>Admin Login</h1>
  <a href="/" class="nav-link">&larr; Back to Dashboard</a>
</div>

<div class="manage-box">
  % if ($error) {
    <div class="banner banner-stop" style="margin-bottom: 1rem;"><%= $error %></div>
  % }
  <div class="card">
    <h2>Sign In to Manage Countdowns</h2>
    <form method="post" action="/login">
       <input type="hidden" name="csrf_token" value="<%= csrf_token %>">
       <div class="form-row">
         <input type="password" name="password" placeholder="Admin password" autofocus required>
         <button type="submit" class="btn-complete">Log In</button>
       </div>
     </form>
  </div>
</div>

@@ manage.html.ep
% layout 'default';
% title 'Manage Countdowns';
<div class="topbar">
  <h1>Manage Countdowns (<%= $count %> / <%= $max_countdowns %>)</h1>
  <div class="manage-actions">
    <a href="/" class="nav-link">&larr; Back to Dashboard</a>
    <form method="post" action="/logout">
      %= csrf_field
      <button type="submit" class="btn-reset" style="width: auto;">Logout</button>
    </form>
  </div>
</div>

<div class="manage-box">
  % if ($error) {
    <div class="banner banner-stop" style="margin-bottom: 1rem;"><%= $error %></div>
  % }
  % if ($notice) {
    <div class="banner banner-done" style="margin-bottom: 1rem;"><%= $notice %></div>
  % }

  <div class="card" style="margin-bottom: 1.5rem;">
    <h2>Add New Countdown</h2>
    % if ($count >= $max_countdowns) {
      <p>You have reached the maximum of <%= $max_countdowns %> active countdowns. Remove one below before adding another.</p>
    % } else {
      <p>Starts a fresh countdown from today (<strong><%= Time::Piece->new(time)->ymd %></strong>).</p>
      <form method="post" action="/add">
        %= csrf_field
        <div class="form-row">
          <input type="text" name="name" maxlength="60" placeholder="Unique countdown name" required>
          <input type="number" name="days" list="day-presets" min="1" max="365" value="21" aria-label="Duration in days" title="Duration in days (1-365)" required>
          <datalist id="day-presets">
            <option value="7">1 week (7 days)</option>
            <option value="14">2 weeks (14 days)</option>
            <option value="21">3 weeks (21 days)</option>
            <option value="30">30 days</option>
            <option value="60">60 days</option>
            <option value="90">90 days</option>
          </datalist>
          <button type="submit" class="btn-complete">Add Countdown</button>
        </div>
      </form>
    % }
  </div>

  <div class="card">
    <h2>Existing Countdowns</h2>
    % if (!@$countdowns) {
      <p>No countdowns created yet.</p>
    % } else {
      <ul class="manage-list">
        % for my $item (@$countdowns) {
          <li>
            <div>
              <strong><%= $item->{name} %></strong><br>
              <small>Started <%= $item->{start_date} %> &middot; Day <%= $item->{days_passed} %>/<%= $item->{total_target_days} %></small>
            </div>
            <div class="manage-actions">
              <form class="rename-form" method="post" action="/rename/<%= $item->{id} %>">
                %= csrf_field
                <input type="text" name="name" maxlength="60" value="<%= $item->{name} %>" aria-label="Rename <%= $item->{name} %>" required>
                <button type="submit" class="btn-save">Save</button>
              </form>
              <form method="post" action="/remove/<%= $item->{id} %>" onsubmit="return confirm('Remove this countdown permanently?');">
                %= csrf_field
                <button type="submit" class="btn-danger">Remove</button>
              </form>
            </div>
          </li>
        % }
      </ul>
    % }
  </div>
</div>
