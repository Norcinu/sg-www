# Countdown Tracker (`sgleed-web`)

A lightweight, single-file multi-countdown web application built with Perl and [Mojolicious::Lite](https://mojolicious.org/). It provides a public read-only dashboard alongside a password-protected admin interface for creating, renaming, extending, resetting, and removing countdowns.

## Features

- **Multi-Countdown Dashboard:** Track up to 5 active countdowns simultaneously in a responsive 2-column grid (with an odd 5th card centered on the bottom row).
- **Custom Durations & Extensions:** Set any target duration from `1` to `365` days (defaulting to `21` days with quick presets). When a countdown reaches its target date, mark it completed or extend it by `+1` week (up to `3` extensions).
- **Inline Management (`/manage`):** Add new countdowns, rename existing timers inline with duplicate-name validation, or remove timers permanently.
- **Single-User Session Authentication:**
  - Public visitors can view all countdowns and their status on `/`.
  - Administrative actions (`/manage`, adding, renaming, extending, completing, resetting, and removing) require signing in at `/login`.
  - Passwords are verified against a salted SHA-256 hash stored in `app.conf` using constant-time comparison (`Mojo::Util::secure_compare`), backed by signed `HttpOnly` / `SameSite=Lax` session cookies and Mojolicious CSRF protection.
- **Zero-Database Persistence:** Stores timer state in a local `countdown_state.json` file using atomic write-and-rename updates.

## Requirements

- Perl 5.20+ (uses subroutine signatures)
- `Mojolicious` (`Mojolicious::Lite`)
- Core Perl modules: `Digest::SHA`, `Time::Piece`, `Time::Seconds`

## Quick Start (Local Development)

1. **Clone the repository:**
   ```bash
   git clone [https://github.com/](https://github.com/)<your-username>/sgleed-web.git
   cd sgleed-web
