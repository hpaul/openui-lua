# The session API

A host (a program that draws OpenUI on some screen) talks to the core through one object, the session. The session parses the model's text, keeps the state, runs actions and queries, and keeps a tree of nodes. It never draws. Every call returns a changeset, which lists the nodes the host must draw again.

The code and a shorter reference are in `openui/session.lua`.

## Start a session

```lua
local openui = require("openui")
local lib = assert(openui.library(library_json_text))

local s = openui.session{
  library   = lib,
  functions = { Upper = function(args) return args.text:upper() end },
  tools     = { listTickets = function(args, done) return { rows = {} } end },
  on_action = function(event) end,   -- the model or the host must act
  on_state  = function(snapshot) end, -- the user or an action changed state
  on_error  = function(errors) end,  -- the error list changed
}
```

All options are optional except `library`.

| Option | What it is |
| --- | --- |
| `library` | The compiled component library. |
| `functions` | Library functions (`@Name(...)` calls), name to `function(args)`. |
| `tools` | Tools for queries and mutations, name to `function(args, done)`. |
| `on_action` | Receives host events (see below). |
| `on_state` | Receives a snapshot of the store after a user edit or an action wrote state. Save it to restore later. |
| `on_error` | Receives the full error list when it changes. It is not called while the text is still streaming. |
| `on_changes` | Receives the changeset caused by a late tool result. Without it, those changes wait for `s:take_changes()` or the next call. |
| `state` | A saved snapshot. Its values win over the defaults in the program. |
| `forms` | Which components are forms, and which prop names the form. Default: `{ Form = "name" }`. |
| `fields` | Which components are fields. Default: every component with a `$binding` prop and a `name` prop. |
| `limits` | Overrides for `openui.errors.LIMITS`. |

## Feed the text

```lua
local changes = s:push(chunk)        -- while the model writes
local changes = s:finish()           -- when the model is done
local changes = s:update(text, true) -- or: the whole text so far
```

`update` takes the whole text each time. When the new text continues the old one, only the new part is parsed. Otherwise the text is parsed again from the start, and the state and the node identities are kept where they still fit.

Queries run only after the stream ends. Errors are reported only after the stream ends, because half-written text looks wrong while it arrives.

## Read the tree

`s:root()` returns the root node, and `s:node(id)` returns any node. A node is a table that lives as long as the component it stands for:

| Field | Meaning |
| --- | --- |
| `id` | A number, unique in the session and never reused. |
| `type` | The component name, for example `"Button"`. |
| `props` | The evaluated props. A child component appears as its node table. |
| `prop_keys` | The prop names in order. |
| `children` | The direct child nodes in order. |
| `parent` | The parent node, or nil for the root. |
| `rev` | The session revision of the node's last change. |
| `pending` | True while the node comes from the statement that is still being written. |
| `form` | The name of the nearest form around the node. |
| `statement` | The statement name the node was written as, or nil for an inline component. |
| `value`, `field` | Fields only: the current value, and how the field is stored. |
| `awaiting` | While streaming only: the children this node names that are not written yet, in order, as `{ name, prop, at }` (`at` is the position they will take in that prop's list). Nil when there are none. A slow screen can reserve their place. |

Treat nodes as read-only. When a node's content changes, the session puts a new `props` table on it, so comparing the table is a cheap check.

## Changesets

Every call that can change something returns a changeset:

```lua
{ rev = 12, added = { 4, 5 }, removed = { 2 }, changed = { 1 }, stable = true }
```

- `added` lists new nodes, parents before children.
- `removed` lists nodes that are gone. Their children are listed too.
- `changed` lists nodes whose content differs from before. A node whose content is the same is never listed, even when the session evaluated it again.
- `stable` is false while the text is still streaming.

A node's content is its type, its props (with child nodes counted by id), its `pending` flag, its `awaiting` list and, for fields, its value. So when a child changes, only the child is listed. When a child is added or removed, the parent is listed too, because its list of children changed.

A host for a slow screen can merge the changesets it receives and draw them together on a timer.

## Input

```lua
s:press(id)            -- run the node's `action` prop
s:press(id, "share")   -- run another action prop
s:write(id, "text")    -- the user changed a field
s:refetch("tickets")   -- run a query again
```

Each returns a changeset. `press` does nothing while the text is still streaming.

`write` stores the value. If the field's value prop is a `$variable`, the variable gets the value. Otherwise the field is stored under its form, or at page level when it is not inside a form.

When state changes, the session evaluates again only the nodes that read that state. A node from its own statement records which `$variables`, form fields and query results it read. A component built inside an expression (for example by `@Each`) belongs to the statement whose expression built it.

## Fields and validation

```lua
local f = s:field(id)           -- { value, error, name, form, component_type }
local ok, errors = s:validate("contact")  -- every field of a form
```

The rules come from the field's `rules` prop, for example `{ required: true, email: true }`. `validate(nil)` checks the fields outside any form.

## Host events

`on_action` receives events in the shape of the spec (section 6.3):

```lua
{
  type = "continue_conversation",   -- or "open_url", or a custom action name
  humanFriendlyMessage = "Send",
  params = <object>,                -- { context } or { url } or the action's arguments
  formName = "contact",             -- nil outside a form
  formState = <object>,             -- that form's fields, or the whole page state
}
```

`params` and `formState` are `openui.js` objects (ordered `keys` and `vals`). `openui.json.encode(event.formState)` turns one into JSON text.

`@Set`, `@Reset` and `@Run` run inside the core and send no event.

## Tools

A tool is `function(args, done)`. `args` is an `openui.js` object.

- A tool that answers at once returns the result.
- A tool that answers later returns nil and calls `done(nil, result)` when it has the result, or `done(err)` when it failed.

A result may be an `openui.js` value or a plain Lua table. A tool that raises an error fails. A missing tool fails with the error `tool-not-found`, and the host does not crash.

A mutation is awaited: in `Action([@Run(save), @ToAssistant("Saved")])` the event is sent only after `save` succeeded. A failed mutation stops the remaining actions.

## Other reads

- `s:state()`: a snapshot of the store.
- `s:get(name)`: one stored value.
- `s:errors()`: the current errors (parser, runtime and query errors).
- `s:take_changes()`: changes that late tool results caused, when there is no `on_changes`.
