# GitHub notification plugin for snowcone

This plugin (known on IRC as rutile) receives GitHub webhook notifications and announces them in IRC channels. It runs in hub, the client `snowcone` starts.

## Installing

The plugin needs a Lua `json` module, for example `luarocks install luajson`.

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

## Commands

Every command runs in the client as `/gh_<name>`, and replies in the status log; a problem, such as an unknown project, is reported as the plugin's error. Staff (users whose host starts with `libera/staff/`) can also send the commands marked *staff* to the plugin's nick in private message, as `<name>` without the `gh_`, and get the replies as notices. There, `help [command]` lists those commands or explains one.

| Command | Staff | Effect |
|---|---|---|
| `projects` | staff | List the projects |
| `add_project <repo> <channel>` | | Add a project announced in a channel |
| `set_channel <repo> <channel>` | | Change a project's channel |
| `drop_project <repo>` | | Remove a project |
| `set_credential <authid> <secret>` | | Set the webhook secret of an authid |
| `drop_credential <authid>` | | Remove an authid and its authorizations |
| `authorize <repo> <authid>` | | Let an authid announce a project |
| `deauthorize <repo> <authid>` | | Stop an authid announcing a project |
| `events <repo>` | staff | List the events a project announces |
| `list_events [search]` | staff | List the valid event names, optionally only those containing `search` |
| `event_on <repo> <event>` | staff | Announce an event for a project |
| `event_off <repo> <event>` | staff | Stop announcing an event, even one no longer in `github.events.txt` |
| `event_copy_from_to <from> <to>` | | Copy one project's events to another |
| `get_push_limit <repo>` | staff | Show how many lines one event may announce |
| `set_push_limit <repo> <limit>` | staff | Set it, from 1 to 20. A push announces its latest commit, then earlier commits up to the limit. |
| `mute <key>=<value>...` | staff | Stop announcing events that match every criterion given: `project`, `sender`, `event`, `pr`, `issue`. `event` is a full name, such as `issues:opened`, or an event alone, such as `issues`, for all its actions. `days` and `hours`, added together, limit how long it lasts; without them it lasts until unmuted. |
| `mutes` | staff | List the mutes, with their ids and time left. Expired mutes are removed. |
| `unmute <id>` | staff | Remove a mute |
| `set_port <port>` | | Set the webhook port, used from the next `/reload` |
| `debug_on`, `debug_off` | | Save each request body to `~/.cache/snowcone/gh-notify-<event>-<delivery>.json`, or stop |
| `replay <event> <file>` | | Handle a saved request body again, from that directory |

## Saved data

Projects, credentials, mutes and the port are saved in `github.dat` in the plugins directory, as a Lua table. They are updated by the commands above, so editing the file by hand is rarely needed. If you do edit it, run `/reload` afterwards.
