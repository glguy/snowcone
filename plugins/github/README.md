# GitHub notification plugin for snowcone

This plugin (known on IRC as rutile) receives GitHub webhook notifications and announces them in IRC channels. It runs in hub, the client `snowcone` starts.

## Installing

The plugin needs a Lua module that reads JSON: `dkjson` (`apt install lua-dkjson` on Debian and Ubuntu, or `luarocks install dkjson`) or `luajson`.

Put `github.lua` and `github.events.txt` in the plugins directory, `~/.config/snowcone/plugins/` by default. Symlinks to this directory work. Then enable the plugin in `~/.config/snowcone/hub.toml` and name the network it works on:

```toml
[plugins]
modules = ['github']

[plugins.custom.github]
network = 'libera'
```

Run `/reload` to start it, and again after updating the plugin. `/plugins` says if it failed to start, and `/status` has the error. Click `[github]` there for the plugin's view, which lists the projects, their channels and how many events each announces.

## The webhook server

The plugin listens for HTTP on `[::1]` at port 8000. Change the port with `/gh_set_port <port>`; it takes effect at the next `/reload`. Put a reverse proxy such as nginx in front of it to accept requests from GitHub over HTTPS.

| Path | Answer |
|---|---|
| `POST /notify/<authid>` | A GitHub webhook delivery, signed with the secret of `<authid>` |
| `GET /` | A redirect to the rutile repository |
| `GET /robots.txt` | Disallows all crawlers |

## Setting up a project

1. Choose a name, the *authid*, and a secret for the webhook, then set them in the client:

   ```
   /gh_set_credential <authid> <secret>
   ```

2. Add the project (`owner/repository`, or an organization's login for organization webhooks), with the channel to announce in. The plugin joins the channel.

   ```
   /gh_add_project Libera-Chat/rutile #rutile
   /gh_authorize Libera-Chat/rutile <authid>
   ```

3. Choose the events to announce. A name is `<event>` or `<event>:<action>`, as listed in `github.events.txt`:

   ```
   /gh_event_on Libera-Chat/rutile push
   /gh_event_on Libera-Chat/rutile pull_request:opened
   ```

4. On GitHub, add a webhook to the repository or organization:
   - **Payload URL:** `https://<your proxy>/notify/<authid>`
   - **Content type:** `application/json`
   - **Secret:** the same secret

A delivery whose signature doesn't match its authid's secret is refused. So is one for a project that the authid isn't authorized for. Deliveries for unknown projects or events that aren't enabled are accepted and ignored. The status log shows what was announced or ignored, and why.

Supported events: `push` (including tags and force pushes), `issues`, `issue_comment`, `commit_comment`, `pull_request`, `pull_request_review`, `pull_request_review_comment`, `check_suite`, `workflow_run`, and `deploy` for r10k deployments. A check suite names only the app that ran it, such as GitHub Actions; `workflow_run` names each workflow, so enable `workflow_run:completed` to see which ones ran.

Announcements quote the start of a comment or review, leaving out the lines it quotes from others and its HTML comments. A pushed commit names its author when that isn't who pushed it.

## Who may do what

In the client you can do everything. Over IRC, the plugin answers private messages from two kinds of people, known by their services account. It takes the account from the `account` tag the server puts on each message, so someone who isn't logged in gets no answer, whatever their nick or host. Account names match in any case, as services compare them.

- **Admins** set projects up and manage them all: projects, their channels, webhook credentials, authorizations and managers. Only the client can add or remove admins, with `/gh_add_admin <account>` and `/gh_drop_admin <account>`.
- **Managers** look after the projects an admin assigned them, with `add_manager <repo> <account>`. For those projects they turn events on and off, change settings and mute. They can read every project's settings.

Messages from anyone else are ignored. A webhook secret set over IRC passes through the network, and any bouncer or client logs that keep private messages.

## Commands

Every command runs in the client as `/gh_<name>`, and replies in the status log; a problem, such as an unknown project, is reported as the plugin's error. Admins and managers send the commands open to them to the plugin's nick in private message, as `<name>` without the `gh_`, and get the replies as notices. There, `help [command]` lists the commands they can use, or explains one.

| Command | Over IRC | Effect |
|---|---|---|
| `projects` | managers | List the projects |
| `add_project <repo> <channel>` | admins | Add a project announced in a channel |
| `set_channel <repo> <channel>` | admins | Change a project's channel, leaving the old one if no project announces there |
| `drop_project <repo>` | admins | Remove a project, with its managers and mutes, leaving its channel if no other project announces there |
| `set_credential <authid> <secret>` | admins | Set the webhook secret of an authid |
| `drop_credential <authid>` | admins | Remove an authid and its authorizations |
| `authorize <repo> <authid>` | admins | Let an authid announce a project |
| `deauthorize <repo> <authid>` | admins | Stop an authid announcing a project |
| `add_manager <repo> <account>` | admins | Let an account manage a project |
| `drop_manager <repo> <account>` | admins | Stop an account managing a project |
| `managers <repo>` | managers | List a project's managers |
| `add_admin <account>` | | Make an account an admin |
| `drop_admin <account>` | | Stop an account being an admin |
| `admins` | admins | List the admins |
| `events <repo>` | managers | List the events a project announces |
| `list_events [search]` | managers | List the valid event names, optionally only those containing `search` |
| `event_on <repo> <event>` | managers | Announce an event for a project |
| `event_off <repo> <event>` | managers | Stop announcing an event, even one no longer in `github.events.txt` |
| `event_copy_from_to <from> <to>` | managers | Copy one project's events to another |
| `settings <repo>` | managers | List a project's [settings](#settings), with their values |
| `set <repo> <setting> <value>` | managers | Change one of a project's settings |
| `mute <key>=<value>...` | managers | Stop announcing events that match every criterion given: `project`, `sender`, `event`, `pr`, `issue`. `event` is a full name, such as `issues:opened`, or an event alone, such as `issues`, for all its actions. `days` and `hours`, added together, limit how long it lasts; without them it lasts until unmuted. A manager must name a project of theirs; only admins can mute across every project. |
| `mutes` | managers | List the mutes, with their ids and time left. Expired mutes are removed. A manager sees those on their projects. |
| `unmute <id>` | managers | Remove a mute; a manager, one on their projects |
| `set_port <port>` | | Set the webhook port, used from the next `/reload` |
| `debug_on`, `debug_off` | | Save each request body to `~/.cache/snowcone/gh-notify-<event>-<delivery>.json`, or stop |
| `replay <event> <file>` | | Handle a saved request body again, from that directory |

A manager's commands that change a project refuse a project they don't manage.

## Settings

Each project has these settings, changed with `set`:

| Setting | Values | Default | Effect |
|---|---|---|---|
| `ci` | `all`, `failures` | `all` | Which check suites and workflow runs to announce: all of them, or only those that completed with a failure, a timeout or a failure to start |
| `enabled` | `on`, `off` | `on` | Announce the project. Turn it off to silence the project for a while: its events, settings and managers are kept, and the plugin stays in its channel. The plugin's view marks it `off`. |
| `push_limit` | 1 to 20 | 1 | How many lines one push may announce: its latest commit, then earlier commits up to the limit |
| `show_repo` | `on`, `off` | `on` | Start announcements with the repository's name, as `[Libera-Chat/rutile]`. Turn it off in a channel that hears from only one repository. |

For example, `/gh_set Libera-Chat/rutile show_repo off`.

## Saved data

Projects with their settings and managers, admins, credentials, mutes and the port are saved in `github.dat` in the plugins directory, as a Lua table. They are updated by the commands above, so editing the file by hand is rarely needed. If you do edit it, run `/reload` afterwards.
