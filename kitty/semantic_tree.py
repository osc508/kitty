#!/usr/bin/env python
# License: GPLv3 Copyright: 2026, Kovid Goyal <kovid at kovidgoyal.net>

# Semantic Tree Protocol (OSC 508), draft 0.3.12, see https://osc508.github.io/spec/
#
# Programs describe their interface as a tree of controls, that is handed to
# the accessibility API of the platform. A tree is text that a program wrote,
# so nothing here trusts it: all the limits are enforced and a message that
# breaks one is discarded whole. The contents of trees are never logged.
#
# Nothing in this module reads a clock, functions that depend on time are
# passed now, in seconds.

import json
import re
from collections.abc import Callable
from typing import Any, NamedTuple

from .fast_data_types import base64_decode, base64_encode

OSC_CODE = 508
MODE_SESSION, MODE_NUMERIC_ACTIONS, MODE_TEXT_ACTIONS = 2508, 2509, 2510
VERSION = 1
# The whole sequence, ESC ] through ST, assuming the longer ST of ESC \
MAX_SEQUENCE_BYTES = 4096
MAX_BODY_BYTES = MAX_SEQUENCE_BYTES - len(f'\x1b]{OSC_CODE};') - len('\x1b\\')
MAX_MESSAGE_BYTES = 1024 * 1024
MAX_ENCODED_BYTES = 4 * ((MAX_MESSAGE_BYTES + 2) // 3)
MAX_KEY_BYTES = 16
MAX_NODES = 10_000
MAX_DEPTH = 64
MAX_CHILDREN = 2000
MAX_TEXT_BYTES = 1024
MAX_VALUE_BYTES = 16 * 1024
MAX_CUSTOM_ACTIONS = 16
MAX_ID = 2**32 - 1
MAX_HELD_BYTES = 2 * MAX_MESSAGE_BYTES

CHUNK_TIMEOUT = 1.0
# How long to wait for the full update a demand asks for before asking again,
# this doubles every time
DEMAND_RETRY, MAX_DEMAND_RETRY = 2.0, 60.0
# A program that sent a bad full update would most likely build the same tree
# again, so asking for another at once would loop forever
BAD_TREE_RETRY, BAD_TREE_TRIES = 10.0, 3
ANNOUNCEMENTS_PER_SECOND = 4

FLAG_NUMERIC_ACTIONS, FLAG_TEXT_ACTIONS, FLAG_BOUNDS = 1, 2, 4
CAPABILITIES = (
    f'?{OSC_CODE};1;{VERSION};{MAX_SEQUENCE_BYTES // 1024};{MAX_MESSAGE_BYTES // 1024};{MAX_NODES};{FLAG_NUMERIC_ACTIONS | FLAG_TEXT_ACTIONS | FLAG_BOUNDS}y'
)
# A demand's reason is 1 when resynchronising after a rejected update, and absent when a consumer starts wanting trees
DEMAND, RESYNC, IDLE = f'?{OSC_CODE};2y', f'?{OSC_CODE};2;1y', f'?{OSC_CODE};3y'

NUMERIC_ACTIONS = {
    'click': 1,
    'focus': 2,
    'expand': 3,
    'collapse': 4,
    'increment': 5,
    'decrement': 6,
    'scroll_into_view': 7,
    'scroll_up': 8,
    'scroll_down': 9,
    'show_context_menu': 10,
    'dismiss': 11,
}
CUSTOM_ACTION = 12
TEXT_ACTIONS = frozenset(('set_value', 'set_selection'))

STRING_FIELDS = 'label', 'description', 'placeholder', 'lang'
BOOL_FIELDS = (
    'selected', 'expanded', 'pressed', 'busy', 'disabled', 'hidden', 'required', 'invalid',
    'protected', 'multiline', 'multiselectable', 'readonly',
)  # fmt: skip
NUMBER_FIELDS = 'num', 'min', 'max', 'step'
COUNT_FIELDS = 'pos', 'size', 'level', 'rows', 'cols', 'row', 'col'
ID_LIST_FIELDS = 'labelled_by', 'described_by', 'controls'
MULTILINE_ROLES = frozenset(('document', 'code', 'log'))

key_pat = re.compile(r'[a-z]+')
value_pat = re.compile(r'[A-Za-z0-9_.,+/=-]*')
number_pat = re.compile(r'[0-9]{1,10}')
control_chars_pat = re.compile('[\x00-\x1f\x7f-\x9f]')
multiline_control_chars_pat = re.compile('[\x00-\x08\x0b-\x1f\x7f-\x9f]')
bidi_pat = re.compile('[\u202a-\u202e\u2066-\u2069]')

Node = dict[str, Any]


class Incomplete(ValueError):
    "The message did not arrive whole, or is not base64 encoded JSON"


class InvalidUpdate(ValueError):
    "The update arrived whole but breaks a rule, the text of the exception must never contain any part of the update"


# Validation {{{
def clean_text(text: Any, max_bytes: int = MAX_TEXT_BYTES, multiline: bool = False) -> str:
    if not isinstance(text, str):
        raise InvalidUpdate('text is not a string')
    try:
        num_bytes = len(text.encode('utf-8'))
    except UnicodeEncodeError:  # JSON can contain escaped lone surrogates
        raise InvalidUpdate('text is not valid Unicode') from None
    if num_bytes > max_bytes:
        raise InvalidUpdate('text too long')
    if (multiline_control_chars_pat if multiline else control_chars_pat).search(text) is not None:
        raise InvalidUpdate('text contains control characters')
    # replaced rather than removed, so that offsets into the text stay valid
    return bidi_pat.sub('\u200b', text)


def is_int(x: Any, minimum: int = 0, maximum: int = MAX_ID) -> bool:
    return isinstance(x, int) and not isinstance(x, bool) and minimum <= x <= maximum


def clean_id(x: Any) -> int:
    if not is_int(x, 1):
        raise InvalidUpdate('invalid node id')
    return int(x)


def clean_id_list(x: Any, max_items: int = MAX_NODES) -> list[int]:
    if not isinstance(x, list):
        raise InvalidUpdate('list of ids is not a list')
    if len(x) > max_items:
        raise InvalidUpdate('too many ids in a list')
    return [clean_id(i) for i in x]


def clean_custom_actions(x: Any) -> list[dict[str, Any]]:
    if not isinstance(x, list):
        raise InvalidUpdate('custom_actions is not a list')
    if len(x) > MAX_CUSTOM_ACTIONS:
        raise InvalidUpdate('too many custom actions')
    ans = []
    for a in x:
        if not isinstance(a, dict) or not is_int(a.get('id'), 1, 65535):
            raise InvalidUpdate('invalid custom action')
        ans.append({'id': a['id'], 'label': clean_text(a.get('label'))})
    return ans


def clean_node(raw: Any) -> Node:
    if not isinstance(raw, dict):
        raise InvalidUpdate('node is not an object')
    # null means absent
    raw = {k: v for k, v in raw.items() if v is not None}
    role = raw.get('role')
    if not isinstance(role, str):
        raise InvalidUpdate('node without a role')
    ans: Node = {'id': clean_id(raw.get('id')), 'role': clean_text(role)}
    for key in STRING_FIELDS:
        if key in raw:
            ans[key] = clean_text(raw[key])
    for key in BOOL_FIELDS:
        if key in raw:
            if not isinstance(raw[key], bool):
                raise InvalidUpdate(f'{key} is not a boolean')
            ans[key] = raw[key]
    for key in NUMBER_FIELDS:
        if key in raw:
            if isinstance(raw[key], bool) or not isinstance(raw[key], (int, float)):
                raise InvalidUpdate(f'{key} is not a number')
            try:
                ans[key] = float(raw[key])
            except OverflowError:
                raise InvalidUpdate(f'{key} is out of range') from None
            if ans[key] - ans[key] != 0:  # infinity, from something like 1e999
                raise InvalidUpdate(f'{key} is out of range')
    for key in COUNT_FIELDS:
        if key in raw:
            if not is_int(raw[key]):
                raise InvalidUpdate(f'{key} is not a count')
            ans[key] = raw[key]
    for key in ID_LIST_FIELDS:
        if key in raw:
            ans[key] = clean_id_list(raw[key])
    ans['children'] = clean_id_list(raw.get('children', []), MAX_CHILDREN)
    actions = raw.get('actions', [])
    if not isinstance(actions, list) or not all(isinstance(a, str) for a in actions):
        raise InvalidUpdate('actions is not a list of names')
    # actions from later versions of the protocol could never be sent
    ans['actions'] = [a for a in actions if a in NUMERIC_ACTIONS or a in TEXT_ACTIONS]
    ans['custom_actions'] = clean_custom_actions(raw.get('custom_actions', []))
    if 'checked' in raw:
        if not isinstance(raw['checked'], bool) and raw['checked'] != 'mixed':
            raise InvalidUpdate('invalid checked')
        ans['checked'] = raw['checked']
    if 'live' in raw:
        if raw['live'] not in ('off', 'polite', 'assertive'):
            raise InvalidUpdate('invalid live')
        ans['live'] = raw['live']
    if 'active' in raw:
        ans['active'] = clean_id(raw['active'])
    if 'bounds' in raw:
        b = raw['bounds']
        if not isinstance(b, list) or len(b) != 4 or not all(is_int(x, -65536, 65536) for x in b):
            raise InvalidUpdate('invalid bounds')
        ans['bounds'] = b
    # The value of a protected node must not be sent, drop it if the program got that wrong
    if not ans.get('protected'):
        if 'value' in raw:
            ans['value'] = clean_text(raw['value'], MAX_VALUE_BYTES, ans.get('multiline', False) or role in MULTILINE_ROLES)
        if 'sel' in raw:
            s = raw['sel']
            if not isinstance(s, dict) or not is_int(s.get('anchor')) or not is_int(s.get('focus')):
                raise InvalidUpdate('invalid sel')
            ans['sel'] = {'anchor': s['anchor'], 'focus': s['focus']}
    return ans


def clean_region(x: Any) -> dict[str, int] | None:
    if x is None:
        return None
    if not isinstance(x, dict) or not is_int(x.get('rows'), 1, 65535):
        raise InvalidUpdate('invalid region')
    cursor = x.get('cursor')
    if cursor is None:
        cursor = x['rows'] - 1
    if not is_int(cursor, 0, x['rows'] - 1):
        raise InvalidUpdate('invalid region')
    return {'rows': x['rows'], 'cursor': cursor}


# }}}


class Tree(NamedTuple):
    "Every node is reachable from root, has one parent and lists only children that exist. Nodes are never changed once stored."

    name: str
    seq: int
    root: int
    focus: int
    presentation: str
    region: dict[str, int] | None
    nodes: dict[int, Node]


def apply_update(old: Tree | None, update: dict[str, Any]) -> Tree:
    "Returns the tree after the update, old is left alone"
    full, seq = update.get('full', False), update.get('seq')
    if not isinstance(full, bool) or not is_int(seq, 0, 2**64):
        raise InvalidUpdate('invalid full or seq')
    base = None
    if not full:
        if old is None or seq != old.seq + 1:
            raise InvalidUpdate('out of sequence')
        base = old

    def get(key: str) -> Any:
        ans = update.get(key)
        if ans is None:
            if base is None:
                raise InvalidUpdate(f'full update without {key}')
            return getattr(base, key)
        return ans

    name, root, focus = clean_text(get('name')), clean_id(get('root')), clean_id(get('focus'))
    presentation = update.get('presentation') or (base.presentation if base else 'replace')
    if presentation not in ('replace', 'supplement'):
        raise InvalidUpdate('invalid presentation')
    # An absent region leaves it alone, while null clears it
    region = clean_region(update['region']) if 'region' in update else (base.region if base else None)
    raw_nodes = update.get('nodes') or []
    if not isinstance(raw_nodes, list):
        raise InvalidUpdate('nodes is not a list')
    if len(raw_nodes) > MAX_NODES:
        raise InvalidUpdate('too many nodes')
    sent = {}
    for raw in raw_nodes:
        node = clean_node(raw)
        if node['id'] in sent:
            raise InvalidUpdate('node sent twice in one update')
        sent[node['id']] = node
    nodes = {**base.nodes, **sent} if base else sent
    for x in clean_id_list(update.get('removed') or []):
        nodes.pop(x, None)

    # Accessibility APIs cannot deal with nodes that have two parents, or cycles
    reachable = {}
    seen = {root}
    todo = [(root, 1)]
    while todo:
        node_id, depth = todo.pop()
        found = nodes.get(node_id)
        if found is None:
            raise InvalidUpdate('child or root that does not exist')
        if depth > MAX_DEPTH:
            raise InvalidUpdate('tree too deep')
        reachable[node_id] = found
        for child in found['children']:
            if child in seen:
                raise InvalidUpdate('node with more than one parent')
            seen.add(child)
            todo.append((child, depth + 1))
    if len(reachable) > MAX_NODES:
        raise InvalidUpdate('too many nodes')
    return Tree(name, seq, root, focus if focus in reachable else root, presentation, region, reachable)


class Params(NamedTuple):
    kind: str
    id: int | None = None
    index: int | None = None
    more: bool = False
    full: bool = False


def parse_params(raw: str) -> Params | None:
    vals = {}
    for pair in raw.split(':'):
        key, sep, val = pair.partition('=')
        if sep and len(key) <= MAX_KEY_BYTES and key_pat.fullmatch(key) and value_pat.fullmatch(val):
            vals[key] = val
    kind = vals.get('t', '')
    if kind not in ('update', 'clear', 'announce'):
        return None

    def num(key: str) -> int | None:
        val = vals.get(key, '')
        return int(val) if number_pat.fullmatch(val) and int(val) < 2**31 else None

    return Params(kind, num('i'), num('n'), vals.get('m') == '1', kind == 'update' and vals.get('f') == '1')


class Partial(NamedTuple):
    params: Params
    chunks: list[bytes]
    size: int
    last_at: float


class Assembler:
    "Puts chunked messages back together"

    def __init__(self) -> None:
        self.partial: Partial | None = None

    def add(self, body: bytes, now: float) -> tuple[Params, bytes | None] | None:
        """
        Returns the encoded payload if this completes a message, None for the payload if there is more to come, or None
        if it was discarded. Losing a chunk discards the message, and with it whatever is still to come of it, as no
        later chunk has the index that is expected.
        """
        head, _, payload = body.partition(b';')
        params = parse_params(str(head, 'utf-8', 'replace'))
        if params is None:
            return None
        p, self.partial = self.partial, None
        if p is not None:
            expected = p.params._replace(index=len(p.chunks), more=params.more)
            if params != expected or now - p.last_at > CHUNK_TIMEOUT:
                p = None
        if len(body) > MAX_BODY_BYTES:
            raise Incomplete('message too long')
        if params.index is None and not params.more:  # the whole message
            return params, payload
        if params.id is None or params.index is None or (p is None and params.index != 0):
            return None
        chunks, size = (p.chunks, p.size) if p else ([], 0)
        size += len(payload)
        if size > MAX_ENCODED_BYTES:
            raise Incomplete('message too long')
        chunks.append(payload)
        if params.more:
            self.partial = Partial(params, chunks, size, now)
            return params, None
        return params, b''.join(chunks)


def decode_payload(encoded: bytes) -> dict[str, Any]:
    if len(encoded) % 4 == 1:
        raise Incomplete('invalid base64')
    try:
        ans = json.loads(base64_decode(encoded + b'=' * (-len(encoded) % 4), True).decode('utf-8'))
    except (ValueError, RecursionError):
        # the exception can contain parts of the payload
        raise Incomplete('payload is not base64 encoded JSON') from None
    if not isinstance(ans, dict):
        raise Incomplete('payload is not a JSON object')
    return ans


class Announcement(NamedTuple):
    text: str
    assertive: bool


class Message(NamedTuple):
    kind: str
    full: bool
    payload: dict[str, Any]
    at: float


class SemanticTree:
    "The OSC 508 session of the program running in a window"

    def __init__(
        self,
        send_csi: Callable[[str], object] = lambda x: None,
        send_osc: Callable[[str], object] = lambda x: None,
        log: Callable[[str], object] = lambda x: None,
    ) -> None:
        self.send_csi, self.send_osc, self.log = send_csi, send_osc, log
        # Whether some consumer wants trees, outlives sessions
        self.wanted = False
        self.enabled = False
        self.clear_session()

    def clear_session(self) -> None:
        self.numeric_actions = self.text_actions = False
        self.tree: Tree | None = None
        self.assembler = Assembler()
        self.announcements: list[Announcement] = []
        self.announced_at: list[float] = []
        self.held: list[Message] = []
        self.held_bytes = 0
        self.waiting = False
        self.retry_at: float | None = None
        self.retry_delay = DEMAND_RETRY
        self.resync = False
        self.bad_trees = 0
        self.started_on_alternate_screen = False
        self.foreground_process_group: int | None = None

    # Lifecycle {{{
    def set_mode(self, mode: int, on: bool, now: float, on_alternate_screen: bool = False, foreground_process_group: int | None = None) -> None:
        if mode == MODE_SESSION:
            self.end()
            if on:
                self.enabled = True
                self.started_on_alternate_screen = on_alternate_screen
                self.foreground_process_group = foreground_process_group
                self.send_csi(CAPABILITIES)
                if self.wanted:
                    self.demand(now)
        elif self.enabled:
            if mode == MODE_NUMERIC_ACTIONS:
                self.numeric_actions = on
            elif mode == MODE_TEXT_ACTIONS:
                self.text_actions = on

    def mode_is_set(self, mode: int) -> bool:
        return {MODE_SESSION: self.enabled, MODE_NUMERIC_ACTIONS: self.numeric_actions, MODE_TEXT_ACTIONS: self.text_actions}[mode]

    def end(self) -> bool:
        "The program is never told, it has usually gone and a shell would take a reply for typing"
        was_enabled, self.enabled = self.enabled, False
        self.clear_session()
        return was_enabled

    def on_alternate_screen_exit(self) -> bool:
        return self.enabled and self.started_on_alternate_screen and self.end()

    def set_wanted(self, wanted: bool, now: float) -> None:
        if wanted is self.wanted:
            return
        self.wanted = wanted
        if self.enabled:
            if wanted:
                self.demand(now)
            else:
                self.waiting = False
                self.retry_at = None
                self.send_csi(IDLE)

    def demand(self, now: float, delay: float = DEMAND_RETRY, resync: bool = False) -> None:
        self.waiting = True
        self.retry_delay = delay
        self.retry_at = now + delay
        self.resync = resync
        self.send_csi(RESYNC if resync else DEMAND)

    def poll(self, now: float, foreground_process_group: int | None = None) -> bool:
        "Call about once a second while enabled. Returns True if the session ended because the program is gone."
        if not self.enabled:
            return False
        if self.foreground_process_group is not None and foreground_process_group != self.foreground_process_group:
            return self.end()
        if self.retry_at is not None and now >= self.retry_at:
            self.demand(now, min(2 * self.retry_delay, MAX_DEMAND_RETRY), self.resync)
        return False

    # }}}

    # Receiving {{{
    def handle_escape_code(self, raw: bytes | memoryview, now: float, hold: bool = False) -> bool:
        """
        Returns True if there is a new tree or something to announce. When hold is True, the output
        of the program is synchronized, and messages take effect when release() is called.
        """
        # Trees cannot be started by stray output, such as a file that contains one
        if not self.enabled:
            return False
        try:
            result = self.assembler.add(bytes(raw), now)
            if result is None:
                return False
            params, encoded = result
            if params.full and self.retry_at is not None:
                # It is arriving so is not overdue yet, if the rest never comes, the retry still happens
                self.retry_at = max(self.retry_at, now + DEMAND_RETRY)
            if encoded is None:
                return False
            message = Message(params.kind, params.full, {} if params.kind == 'clear' else decode_payload(encoded), now)
        except Incomplete as e:
            self.log(f'Discarded an OSC {OSC_CODE} message: {e}')
            return False
        if not hold:
            changed = self.release()
            return self.receive(message) or changed
        self.held.append(message)
        self.held_bytes += len(encoded)
        # a program that sends this much in one frame gets its updates early
        return self.held_bytes > MAX_HELD_BYTES and self.release()

    def release(self) -> bool:
        held, self.held, self.held_bytes = self.held, [], 0
        changed = False
        for m in held:
            changed = self.receive(m) or changed
        return changed

    def receive(self, m: Message) -> bool:
        if m.kind == 'clear':
            changed = self.tree is not None
            self.tree = None
            self.waiting = False
            self.retry_at = None
            return changed
        if m.kind == 'announce':
            return self.announce(m)
        return self.update(m)

    def update(self, m: Message) -> bool:
        full = m.payload.get('full', False) is True
        if full is not m.full:
            self.log(f'Discarded an OSC {OSC_CODE} update: f does not match full')
            return False
        if not full and self.waiting:
            return False  # only a full update is of any use
        had_tree = self.tree is not None
        try:
            self.tree = apply_update(self.tree, m.payload)
        except InvalidUpdate as e:
            self.log(f'Rejected an OSC {OSC_CODE} update: full={full} nodes={len(m.payload.get("nodes") or ())} reason={e}')
            if not full:
                if self.wanted:
                    self.demand(m.at, resync=True)
                else:
                    self.waiting = True
                return False
            self.tree = None
            self.bad_trees += 1
            self.waiting = True
            self.resync = True
            # poll() doubles this
            self.retry_delay = BAD_TREE_RETRY / 2
            self.retry_at = m.at + BAD_TREE_RETRY if self.wanted and self.bad_trees <= BAD_TREE_TRIES else None
            return had_tree
        if full:
            self.waiting = False
            self.retry_at = None
        return True

    def announce(self, m: Message) -> bool:
        priority = m.payload.get('priority', 'polite')
        try:
            if priority not in ('polite', 'assertive'):
                raise InvalidUpdate('invalid priority')
            a = Announcement(clean_text(m.payload.get('text')), priority == 'assertive')
        except InvalidUpdate as e:
            self.log(f'Discarded an OSC {OSC_CODE} announcement: {e}')
            return False
        self.announced_at = [t for t in self.announced_at if m.at - t < 1]
        if len(self.announced_at) < ANNOUNCEMENTS_PER_SECOND:
            self.announced_at.append(m.at)
            self.announcements.append(a)
        elif self.announcements:
            self.announcements[-1] = a  # only the latest is news
        else:
            return False
        return True

    def take_announcements(self) -> list[Announcement]:
        ans, self.announcements = self.announcements, []
        return ans

    # }}}

    def as_json(self) -> bytes:
        "The tree in the form used by cocoa_accessibility.m, empty if there is none"
        t = self.tree
        if t is None:
            return b''
        return json.dumps(
            {
                'name': t.name,
                'root': t.root,
                'focus': t.focus,
                'replace': t.presentation == 'replace',
                'region': t.region or {},
                'numeric_actions': self.numeric_actions,
                'text_actions': self.text_actions,
                'nodes': list(t.nodes.values()),
            }
        ).encode('utf-8')

    def act(self, node_id: int, action: str, data: dict[str, Any] | None = None) -> bool:
        "Send an action to the program, if the node accepts it and the program can receive it"
        node = self.tree.nodes.get(node_id) if self.tree else None
        if node is None or node.get('disabled'):
            return False
        prefix = f'?{OSC_CODE};4;{node_id >> 16};{node_id & 0xFFFF}'
        if action == 'custom':
            custom_id = (data or {}).get('id')
            if not self.numeric_actions or not any(a['id'] == custom_id for a in node['custom_actions']):
                return False
            self.send_csi(f'{prefix};{CUSTOM_ACTION};{custom_id}y')
            return True
        if action not in node['actions']:
            return False
        if action in NUMERIC_ACTIONS:
            if not self.numeric_actions:
                return False
            self.send_csi(f'{prefix};{NUMERIC_ACTIONS[action]}y')
            return True
        if not self.text_actions:
            return False
        payload = base64_encode(json.dumps(data or {}, ensure_ascii=False).encode('utf-8')).decode('ascii')
        self.send_osc(f'{OSC_CODE};t=action:node={node_id}:do={action};{payload}')
        return True
