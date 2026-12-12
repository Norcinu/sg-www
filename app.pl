#!/usr/bin/env perl
use Mojolicious::Lite -signatures;
use Mojo::File qw(path);
use Mojo::JSON qw(decode_json encode_json);
use Time::Piece;
use Time::Seconds qw(ONE_DAY);

my $config = plugin 'Config' => {file => path(__FILE__)->sibling('app.conf')};
app->secrets($config->{secrets});
app->sessions->secure(1) if app->mode eq 'production';

my $STATE_FILE     = path(__FILE__)->sibling('countdown_state.json');
my $BASE_DAYS      = 21; # 3 weeks
my $EXTEND_DAYS    = 7;  # 1 week per extension
my $MAX_EXTENSIONS = 3;
my $MAX_COUNTDOWNS = 5;

sub today_midnight {
    my $now = localtime;
    return Time::Piece->strptime($now->ymd, '%Y-%m-%d');
}

sub make_id {
    return sprintf('%x%04x', time, int(rand(0xffff)));
}

sub load_state {
    if (-e $STATE_FILE) {
        my $data = decode_json($STATE_FILE->slurp);

        # Auto-migrate legacy single-countdown JSON format if present
        if (ref $data eq 'HASH' && !exists $data->{countdowns} && exists $data->{start_date}) {
            my $migrated = {
                countdowns => [{
                    id         => make_id(),
                    name       => 'Primary Countdown',
                    start_date => $data->{start_date},
                    extensions => $data->{extensions} // 0,
                    completed  => $data->{completed}  // 0,
                }],
            };
            save_state($migrated);
            return $migrated;
        }

        $data->{countdowns} //= [];
        return $data;
    }

    my $state = {countdowns => []};
    save_state($state);
    return $state;
}

sub save_state ($state) {
    $STATE_FILE->spew(encode_json($state));
}

sub find_countdown ($state, $id) {
    return unless defined $id;
    for my $item (@{$state->{countdowns}}) {
        return $item if ($item->{id} // '') eq $id;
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

get '/' => sub ($c) {
    my $state = load_state();
    my @cards = map { compute_metrics($_) } @{$state->{countdowns}};

    $c->stash(
        countdowns     => \@cards,
        count          => scalar(@cards),
        max_countdowns => $MAX_COUNTDOWNS,
    );
    $c->render(template => 'index');
};

get '/manage' => sub ($c) {
    my $state = load_state();
    my @cards = map { compute_metrics($_) } @{$state->{countdowns}};

    $c->stash(
        countdowns     => \@cards,
        count          => scalar(@cards),
        max_countdowns => $MAX_COUNTDOWNS,
        error          => $c->flash('error'),
        notice         => $c->flash('notice'),
    );
    $c->render(template => 'manage');
};

# Validate CSRF token for all browser POST routes
under sub ($c) {
    my $v = $c->validation;
    return 1 unless $v->csrf_protect->has_error('csrf_token');

    $c->render(text => 'Bad CSRF token!', status => 403);
    return undef;
};

post '/add' => sub ($c) {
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
};

post '/remove/:id' => sub ($c) {
    my $id    = $c->param('id');
    my $state = load_state();
    my $item  = find_countdown($state, $id);

    if ($item) {
        my $removed_name = $item->{name};
        @{$state->{countdowns}} = grep { $_->{id} ne $id } @{$state->{countdowns}};
        save_state($state);
        $c->flash(notice => "Removed \"$removed_name\".");
    }

    $c->redirect_to('/manage');
};

post '/complete/:id' => sub ($c) {
    my $id    = $c->param('id');
    my $state = load_state();
    my $item  = find_countdown($state, $id);

    if ($item && !$item->{completed}) {
        $item->{completed} = 1;
        save_state($state);
    }
    $c->redirect_to('/');
};

post '/extend/:id' => sub ($c) {
    my $id    = $c->param('id');
    my $state = load_state();
    my $item  = find_countdown($state, $id);

    if ($item && !$item->{completed} && $item->{extensions} < $MAX_EXTENSIONS) {
        $item->{extensions}++;
        save_state($state);
    }
    $c->redirect_to('/');
};

post '/reset/:id' => sub ($c) {
    my $id    = $c->param('id');
    my $state = load_state();
    my $item  = find_countdown($state, $id);

    if ($item) {
        $item->{start_date} = today_midnight()->ymd;
        $item->{extensions} = 0;
        $item->{completed}  = 0;
        save_state($state);
    }
    $c->redirect_to('/');
};

post '/rename/:id' => sub ($c) {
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
        $c->flash(error => 'Please enter a countdown name between 1 and 60 characters long.');
        return $c->redirect_to('/manage');
    }

    for my $existing (@{$state->{countdowns}}) {
        next if $existing->{id} eq $id;

        if (lc($existing->{name}) eq lc($new_name)) {
            $c->flash(error => "A countdown named \"$new_name\" already exists.");
            return $c->redirect_to('/manage');
        }

        my $old_name = $item->{name};
        $item->{name} = $new_name;
        save_state($state);

        $c->flash(notice => "Renamed \"old_name\" to \"$new_name\".");
        $c->redirect_to('/manage');
    }
};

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
    * { box-sizing: border-box; }
    body {
      font-family: system-ui, -apple-system, sans-serif;
      max-width: 1120px;
      margin: 2.5rem auto;
      padding: 0 1.25rem;
      line-height: 1.5;
      color: #1f2328;
    }
    .topbar {
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 1.75rem;
      padding-bottom: 0.75rem;
      border-bottom: 1px solid #d0d7de;
    }
    .topbar h1 {
      font-size: 1.45rem;
      margin: 0;
    }
    .nav-link {
      display: inline-block;
      padding: 0.45rem 0.95rem;
      border-radius: 6px;
      border: 1px solid #d0d7de;
      background: #f6f8fa;
      color: #1f2328;
      text-decoration: none;
      font-size: 0.9rem;
      font-weight: 500;
    }
    .nav-link:hover { background: #eaeef2; }
    .grid {
      display: grid;
      grid-template-columns: repeat(2, 1fr);
      gap: 1.5rem;
    }
    /* Center the final card when there is an odd count (1, 3, or 5) */
    .grid > .card:last-child:nth-child(odd) {
      grid-column: 1 / -1;
      width: 100%;
      max-width: calc(50% - 0.75rem);
      margin: 0 auto;
    }
    @media (max-width: 720px) {
      .grid { grid-template-columns: 1fr; }
      .grid > .card:last-child:nth-child(odd) { max-width: 100%; }
    }
    .card {
      border: 1px solid #d0d7de;
      border-radius: 8px;
      padding: 1.5rem;
      background: #f6f8fa;
      display: flex;
      flex-direction: column;
      justify-content: space-between;
    }
    .card h2 {
      margin: 0 0 0.75rem 0;
      font-size: 1.2rem;
    }
    .stats {
      list-style: none;
      padding: 0;
      margin: 0.5rem 0 1rem 0;
    }
    .stats li {
      padding: 0.4rem 0;
      border-bottom: 1px solid #e5e8ec;
      display: flex;
      justify-content: space-between;
    }
    .actions {
      display: flex;
      flex-wrap: wrap;
      gap: 0.75rem;
      margin-top: 1rem;
    }
    .card-footer {
      margin-top: 1.25rem;
      padding-top: 0.75rem;
      border-top: 1px solid #e5e8ec;
      display: flex;
      justify-content: flex-end;
    }
    button {
      padding: 0.5rem 1rem;
      border-radius: 6px;
      border: 1px solid #1f2328;
      font-size: 0.9rem;
      cursor: pointer;
    }
    .btn-complete { background: #1a7f37; color: #fff; border-color: #1a7f37; }
    .btn-extend   { background: #0969da; color: #fff; border-color: #0969da; }
    .btn-danger   { background: #cf222e; color: #fff; border-color: #cf222e; }
    .btn-reset    { background: #fff; color: #57606a; border-color: #d0d7de; font-size: 0.82rem; padding: 0.35rem 0.75rem; }
    .banner {
      padding: 0.75rem 1rem;
      border-radius: 6px;
      font-weight: 600;
      margin-top: 0.75rem;
    }
    .banner-done { background: #dafbe1; color: #116329; }
    .banner-stop { background: #ffebe9; color: #82071e; }
    .manage-box {
      max-width: 640px;
      margin: 0 auto;
    }
    .form-row {
      display: flex;
      gap: 0.75rem;
      margin-top: 0.75rem;
    }
    .form-row input[type="text"] {
      flex: 1;
      padding: 0.55rem 0.75rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.95rem;
    }
    .manage-list {
      list-style: none;
      padding: 0;
      margin: 1rem 0 0 0;
    }
    .manage-list li {
      display: flex;
      justify-content: space-between;
      align-items: center;
      padding: 0.65rem 0;
      border-bottom: 1px solid #e5e8ec;
    }
    .empty-state {
      text-align: center;
      padding: 3rem 1rem;
      border: 1px dashed #d0d7de;
      border-radius: 8px;
      background: #f6f8fa;
    }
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
      width: 190px;
    }
    .btn-save {
      background: #0969da;
      color: #fff;
      border-color: #0969da;
      font-size: 0.85rem;
      padding: 0.35rem 0.75rem;
    }
    .form-row input[type="number"] {
      width: 110px;
      padding: 0.55rem 0.75rem;
      border: 1px solid #d0d7de;
      border-radius: 6px;
      font-size: 0.95rem;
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
  <a href="/manage" class="nav-link">Add / Remove Countdowns</a>
</div>

@@ index.html.ep
% layout 'default';
% title 'Countdown Tracker';
<div class="topbar">
  <h1>Countdown Tracker (<%= $count %> / <%= $max_countdowns %>)</h1>
  <a href="/manage" class="nav-link">Add / Remove Countdowns</a>
</div>

% if (!@$countdowns) {
  <div class="empty-state">
    <p>No active countdowns yet.</p>
    <a href="/manage" class="nav-link">Create your first countdown</a>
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
          % } else {
            <p>Countdown active — check back daily.</p>
          % }
        </div>

        <div class="card-footer">
          <form method="post" action="/reset/<%= $item->{id} %>" onsubmit="return confirm('Reset timer for &quot;<%= $item->{name} %>&quot; back to Day 0?');">
            %= csrf_field
            <button type="submit" class="btn-reset">Reset Timer</button>
          </form>
        </div>
      </div>
    % }
  </div>
% }

@@ manage.html.ep
% layout 'default';
% title 'Manage Countdowns';
<div class="topbar">
  <h1>Add / Remove Countdowns (<%= $count %> / <%= $max_countdowns %>)</h1>
  <a href="/" class="nav-link">&larr; Back to Dashboard</a>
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
