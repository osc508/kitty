#!/usr/bin/env python
# License: GPLv3 Copyright: 2026, Kovid Goyal <kovid at kovidgoyal.net>

# Semantic Tree Protocol (OSC 508), draft 0.3.25, see https://osc508.github.io/spec/
#
# Programs describe their interface as a tree of controls, that is handed to
# the accessibility API of the platform. A tree is text that a program wrote,
# so nothing here trusts it: all the limits are enforced and a message that
# breaks one is discarded whole, while a field that cannot be used is ignored.
# The contents of trees are never logged.
#
# Nothing in this module reads a clock, functions that depend on time are
# passed now, in seconds.

import json
import re
from collections.abc import Callable
from math import isfinite
from secrets import randbelow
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
MAX_RELATED = 16
MAX_ID = 2**32 - 1
MAX_SEQ = 2**53 - 1
MAX_INT = 2**63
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
    f'?{OSC_CODE};1;{VERSION};{MAX_SEQUENCE_BYTES // 1024};{MAX_MESSAGE_BYTES // 1024};{MAX_NODES};{FLAG_NUMERIC_ACTIONS | FLAG_TEXT_ACTIONS | FLAG_BOUNDS}'
)
MAX_KEY_PART = 65535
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
    'selected', 'expanded', 'pressed', 'busy', 'disabled', 'required', 'invalid',
    'multiline', 'multiselectable', 'readonly',
)  # fmt: skip
NUMBER_FIELDS = 'num', 'min', 'max', 'step'
COUNT_FIELDS = {'pos': 1, 'size': 0, 'level': 1, 'rows': 0, 'cols': 0, 'row': 0, 'col': 0}  # and the least they can be
ID_LIST_FIELDS = 'labelled_by', 'described_by', 'controls'
TABLE_ROLES = frozenset(('table', 'grid'))
CELL_ROLES = frozenset(('cell', 'gridcell', 'columnheader', 'rowheader'))
MULTILINE_ROLES = frozenset(('document', 'code', 'log'))
ORIENTED_ROLES = frozenset((
    'slider', 'tablist', 'toolbar', 'menubar', 'separator', 'scrollbar', 'listbox', 'menu', 'tree', 'radiogroup'))

key_pat = re.compile(r'[a-z]+')
value_pat = re.compile(r'[A-Za-z0-9_.,+/=-]*')
number_pat = re.compile(r'[0-9]{1,10}')
control_chars_pat = re.compile('[\x00-\x1f\x7f-\x9f]')
multiline_control_chars_pat = re.compile('[\x00-\x08\x0b-\x1f\x7f-\x9f]')
surrogate_pat = re.compile(rb'\\u[dD][89a-fA-F]')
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
    if len(text.encode('utf-8')) > max_bytes:
        raise InvalidUpdate('text too long')
    if (multiline_control_chars_pat if multiline else control_chars_pat).search(text) is not None:
        raise InvalidUpdate('text contains control characters')
    # replaced rather than removed, so that offsets into the text stay valid
    return bidi_pat.sub('\u200b', text)


def as_int(x: Any, minimum: int = 0, maximum: int = MAX_ID) -> int | None:
    "None if x is not a number without a fraction, however it is written, or is out of range"
    if isinstance(x, float) and x.is_integer():
        x = int(x)
    return x if isinstance(x, int) and not isinstance(x, bool) and minimum <= x <= maximum else None


def as_float(x: Any) -> float | None:
    if isinstance(x, bool) or not isinstance(x, (int, float)):
        return None
    try:
        ans = float(x)
    except OverflowError:
        return None
    return ans if isfinite(ans) else None  # infinity comes from something like 1e999


def as_list(x: Any) -> list[Any]:
    return x if isinstance(x, list) else []


def required_list(raw: dict[str, Any], key: str) -> list[Any]:
    "A list the tree depends on, so it cannot be ignored if it is wrong"
    ans = raw.get(key)
    if ans is None:
        return []
    if not isinstance(ans, list):
        raise InvalidUpdate(f'{key} is not a list')
    return ans


def clean_id(x: Any) -> int:
    ans = as_int(x, 1)
    if ans is None:
        raise InvalidUpdate('invalid node id')
    return ans


def clean_custom_actions(x: list[Any]) -> list[dict[str, Any]]:
    if len(x) > MAX_CUSTOM_ACTIONS:
        raise InvalidUpdate('too many custom actions')
    ans = []
    for a in x:
        if isinstance(a, dict) and (action_id := as_int(a.get('id'), 1, 65535)) is not None and isinstance(a.get('label'), str):
            ans.append({'id': action_id, 'label': clean_text(a['label'])})
    return ans


def clean_bounds(x: Any) -> list[int] | None:
    if not isinstance(x, list) or len(x) != 4:
        return None
    ans = [n for v, least in zip(x, (-65535, -65535, 0, 0)) if (n := as_int(v, least, 65535)) is not None]
    return ans if len(ans) == 4 else None


def clean_sel(x: Any) -> dict[str, int] | None:
    if not isinstance(x, dict):
        return None
    anchor, focus = as_int(x.get('anchor')), as_int(x.get('focus'))
    return None if anchor is None or focus is None else {'anchor': anchor, 'focus': focus}


def clean_related(ids: list[Any]) -> list[int]:
    "Only the first different ids count, up to a limit"
    ans: list[int] = []
    for x in ids:
        if (i := as_int(x, 1)) is not None and i not in ans:
            ans.append(i)
            if len(ans) == MAX_RELATED:
                break
    return ans


def clean_node(raw: Any) -> Node:
    """
    Fields that cannot be used are left out. Only a mistake in what the shape of the tree depends on, a broken limit or
    a control character is an error.
    """
    if not isinstance(raw, dict):
        raise InvalidUpdate('node is not an object')
    role = raw.get('role')
    if not isinstance(role, str):
        role = 'generic'
    ans: Node = {'id': clean_id(raw.get('id')), 'role': clean_text(role, MAX_MESSAGE_BYTES)}
    children = required_list(raw, 'children')
    if len(children) > MAX_CHILDREN:
        raise InvalidUpdate('too many children')
    ans['children'] = [clean_id(x) for x in children]

    def put(key: str, val: Any) -> None:
        if val is not None:
            ans[key] = val

    def renamed(key: str, old_key: str) -> Any:
        "Programs that are already out send the names from before draft 0.3.22"
        ans = raw.get(key)
        return raw.get(old_key) if ans is None else ans

    for key in STRING_FIELDS:
        if isinstance(raw.get(key), str):
            ans[key] = clean_text(raw[key])
    for key in BOOL_FIELDS:
        if isinstance(raw.get(key), bool):
            ans[key] = raw[key]
    for key in NUMBER_FIELDS:
        put(key, as_float(raw.get(key)))
    for key, least in COUNT_FIELDS.items():
        put(key, as_int(raw.get(key), least))
    for key in ID_LIST_FIELDS:
        if key in raw:
            ans[key] = clean_related(as_list(raw[key]))
    actions = [clean_text(a, MAX_MESSAGE_BYTES) for a in as_list(raw.get('actions')) if isinstance(a, str)]
    # actions from later versions of the protocol could never be sent
    ans['actions'] = [a for a in actions if a in NUMERIC_ACTIONS or a in TEXT_ACTIONS]
    ans['custom_actions'] = clean_custom_actions(as_list(raw.get('custom_actions')))
    checked, live = raw.get('checked'), raw.get('live')
    if isinstance(checked, bool) or checked == 'mixed':
        # these are either on or off
        ans['checked'] = False if checked == 'mixed' and role in ('radio', 'menuitemradio', 'switch') else checked
    if (popup := raw.get('has_popup')) in ('menu', 'listbox', 'tree', 'grid', 'dialog'):
        ans['has_popup'] = popup
    # on any other role it means nothing
    if role in ORIENTED_ROLES and (orientation := raw.get('orientation')) in ('horizontal', 'vertical'):
        ans['orientation'] = orientation
    if isinstance(live, str) and live in ('off', 'polite', 'assertive'):
        ans['live'] = live
    put('active', as_int(renamed('active_descendant', 'active'), 1))
    put('bounds', clean_bounds(raw.get('bounds')))
    # Any mistake counts as true, so that it cannot expose a password
    if any(raw.get(key) is not None and raw[key] is not False for key in ('secret', 'protected')):
        ans['protected'] = True
    else:
        # these must not be sent for a protected node, they are dropped if the program got that wrong
        if isinstance(raw.get('value'), str):
            ans['value'] = clean_text(raw['value'], MAX_VALUE_BYTES, ans.get('multiline', False) or role in MULTILINE_ROLES)
        put('sel', clean_sel(renamed('selection', 'sel')))
    return ans


def clean_region(x: Any) -> dict[str, int] | None:
    rows = as_int(x.get('rows'), 1, 65535) if isinstance(x, dict) else None
    if rows is None:
        return None
    cursor = as_int(x.get('cursor'), 0, rows - 1)
    return {'rows': rows, 'cursor': rows - 1 if cursor is None else cursor}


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
    full, seq = update.get('full') is True, as_int(update.get('seq'), 0, MAX_SEQ)
    if seq is None:
        raise InvalidUpdate('invalid seq')
    base = None
    if not full:
        if old is None or seq != old.seq + 1:
            raise InvalidUpdate('out of sequence')
        base = old

    def get(key: str, val: Any) -> Any:
        if val is not None:
            return val
        if base is None:
            raise InvalidUpdate(f'full update without {key}')
        return getattr(base, key)

    name = clean_text(get('name', update['name'] if isinstance(update.get('name'), str) else None))
    root = get('root', None if update.get('root') is None else clean_id(update['root']))
    # any integer will do, as one that names no node falls back to the root
    focus = get('focus', as_int(update.get('focus'), -MAX_INT, MAX_INT))
    presentation = update.get('presentation')
    if presentation not in ('replace', 'supplement'):
        presentation = base.presentation if base else 'replace'
    # A region that is absent or invalid leaves it alone, while null clears it
    region = clean_region(update.get('region'))
    if region is None and base and update.get('region', '') is not None:
        region = base.region
    raw_nodes = required_list(update, 'nodes')
    if len(raw_nodes) > MAX_NODES:
        raise InvalidUpdate('too many nodes')
    sent = {}
    for raw in raw_nodes:
        node = clean_node(raw)
        if node['id'] in sent:
            raise InvalidUpdate('node sent twice in one update')
        sent[node['id']] = node
    nodes = {**base.nodes, **sent} if base else sent
    for x in required_list(update, 'removed'):
        x = as_int(x, -MAX_INT, MAX_INT)
        if x is None:
            raise InvalidUpdate('removed has something that is not an id')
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


def places_in_table(nodes: dict[int, Node], table_id: int) -> dict[int, tuple[int, int]]:
    """
    The row and column of every cell in a table, from 0, in the order of the tree. Programs say where cells are with row and
    col. Where they do not, a cell comes after the one before it. The protocol has no cells that span several of them.
    """
    ans: dict[int, tuple[int, int]] = {}
    next_row = 0

    def children_of(node: Node) -> list[Node]:
        return [nodes[x] for x in node['children']]

    def cells_in(node: Node) -> list[Node]:
        found = []
        for child in children_of(node):
            if child['role'] in CELL_ROLES:
                found.append(child)
            elif child['role'] in ('group', 'generic'):
                found.extend(cells_in(child))
        return found

    def add_rows(node: Node) -> None:
        # What is inside a cell, such as another table, is not part of this one
        nonlocal next_row
        for child in children_of(node):
            if child['role'] == 'row':
                cells = cells_in(child)
                row = next((x['row'] for x in (child, *cells) if 'row' in x), next_row)
                next_row = row + 1
                next_col = 0
                for cell in cells:
                    col = cell.get('col', next_col)
                    next_col = col + 1
                    ans[cell['id']] = cell.get('row', row), col
            elif child['role'] in ('rowgroup', 'group', 'generic'):
                add_rows(child)

    add_rows(nodes[table_id])
    return ans


def table_headers(nodes: dict[int, Node], places: dict[int, tuple[int, int]]) -> dict[str, Any]:
    "The headers of every column and row that has some. Every cell can have many, so this does not list them for each"
    ans: dict[str, Any] = {'cells': list(places), 'column_headers': {}, 'row_headers': {}}
    for node_id, (row, col) in places.items():
        role = nodes[node_id]['role']
        if role == 'columnheader':
            ans['column_headers'].setdefault(col, []).append(node_id)
        elif role == 'rowheader':
            ans['row_headers'].setdefault(row, []).append(node_id)
    return ans


def new_key() -> str:
    """
    The key that tells the program that started a session from text that is only printed, such as a file or a log.
    It is sent to the program with the capabilities, where printed text cannot see it, and every sequence has to
    repeat it. It must never be logged. No part of it is zero, as an empty parameter counts as zero.
    """
    return '.'.join(str(1 + randbelow(MAX_KEY_PART)) for _ in range(3))


def capabilities(key: str) -> str:
    return f'{CAPABILITIES};{key.replace(".", ";")}y'


class Params(NamedTuple):
    kind: str
    id: int | None = None
    index: int | None = None
    more: bool = False
    full: bool = False
    key: str = ''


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

    return Params(kind, num('i'), num('n'), vals.get('m') == '1', kind == 'update' and vals.get('f') == '1', vals.get('k', ''))


class Partial(NamedTuple):
    params: Params
    chunks: list[bytes]
    size: int
    last_at: float


class Assembler:
    "Puts chunked messages back together"

    def __init__(self, key: str = '') -> None:
        self.key = key
        self.partial: Partial | None = None

    def add(self, body: bytes, now: float) -> tuple[Params, bytes | None] | None:
        """
        Returns the encoded payload if this completes a message, None for the payload if there is more to come, or None
        if it was discarded. Losing a chunk discards the message, and with it whatever is still to come of it, as no
        later chunk has the index that is expected.
        """
        head, _, payload = body.partition(b';')
        params = parse_params(str(head, 'utf-8', 'replace'))
        # A sequence without the session key is text that was only printed, such as a file that contains one. It is as
        # if it was not there, so it does not interrupt a chunked message either.
        if params is None or not self.key or params.key != self.key:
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


def not_json(name: str) -> None:
    # Python accepts NaN and Infinity
    raise ValueError(f'{name} is not JSON')


def decode_payload(encoded: bytes) -> dict[str, Any]:
    if len(encoded) % 4 == 1:
        raise Incomplete('invalid base64')
    try:
        data = base64_decode(encoded + b'=' * (-len(encoded) % 4), True)
        ans = json.loads(data.decode('utf-8'), parse_constant=not_json)
        if surrogate_pat.search(data) is not None:
            # fails if there is a lone surrogate, which can only be sent escaped
            json.dumps(ans, ensure_ascii=False).encode('utf-8')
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
        # Tests need keys that they know
        self.new_key: Callable[[], str] = new_key
        self.clear_session()

    def clear_session(self) -> None:
        self.numeric_actions = self.text_actions = False
        self.tree: Tree | None = None
        self.assembler = Assembler()
        self.announcements: list[Announcement] = []
        self.announced_at: list[float] = []
        # The latest of those that were too many, taken once the second is over
        self.late_announcement: Announcement | None = None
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
                # every session gets a new key, also if the mode was already set
                key = self.new_key()
                self.assembler = Assembler(key)
                self.send_csi(capabilities(key))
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
        full = m.payload.get('full') is True
        if full is not m.full:
            self.log(f'Discarded an OSC {OSC_CODE} update: f does not match full')
            return False
        if not full and self.waiting:
            return False  # only a full update is of any use
        had_tree = self.tree is not None
        try:
            self.tree = apply_update(self.tree, m.payload)
        except InvalidUpdate as e:
            self.log(f'Rejected an OSC {OSC_CODE} update: full={full} nodes={len(as_list(m.payload.get("nodes")))} reason={e}')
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
        try:
            a = Announcement(clean_text(m.payload.get('text')), m.payload.get('priority') == 'assertive')
        except InvalidUpdate as e:
            self.log(f'Discarded an OSC {OSC_CODE} announcement: {e}')
            return False
        self.release_late_announcement(m.at)
        if self.can_announce(m.at):
            self.announced_at.append(m.at)
            self.announcements.append(a)
            return True
        self.late_announcement = a  # only the latest is news
        return False

    def can_announce(self, now: float) -> bool:
        self.announced_at = [t for t in self.announced_at if now - t < 1]
        return len(self.announced_at) < ANNOUNCEMENTS_PER_SECOND

    def release_late_announcement(self, now: float) -> bool:
        "Returns True if there is something to announce that had to wait"
        if self.late_announcement is None or not self.can_announce(now):
            return False
        self.announced_at.append(now)
        self.announcements.append(self.late_announcement)
        self.late_announcement = None
        return True

    @property
    def late_announcement_due_at(self) -> float | None:
        "When to call release_late_announcement()"
        return self.announced_at[0] + 1 if self.late_announcement is not None else None

    def take_announcements(self) -> list[Announcement]:
        ans, self.announcements = self.announcements, []
        return ans

    # }}}

    def as_json(self) -> bytes:
        "The tree in the form used by cocoa_accessibility.m, empty if there is none"
        t = self.tree
        if t is None:
            return b''
        nodes, tables = dict(t.nodes), {}
        for table_id, table in t.nodes.items():
            if table['role'] in TABLE_ROLES:
                places = places_in_table(t.nodes, table_id)
                tables[table_id] = table_headers(t.nodes, places)
                for node_id, place in places.items():
                    nodes[node_id] = {**t.nodes[node_id], 'table': table_id, 'place': place}
        return json.dumps(
            {
                'name': t.name,
                'root': t.root,
                'focus': t.focus,
                'replace': t.presentation == 'replace',
                'region': t.region or {},
                'numeric_actions': self.numeric_actions,
                'text_actions': self.text_actions,
                'tables': tables,
                'nodes': list(nodes.values()),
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
        data = dict(data or {})
        if isinstance(data.get('value'), str):
            # It comes from outside the program, which may take it for typing
            multiline = node.get('multiline', False) or node['role'] in MULTILINE_ROLES
            data['value'] = (multiline_control_chars_pat if multiline else control_chars_pat).sub('', data['value'])
        payload = base64_encode(json.dumps(data, ensure_ascii=False).encode('utf-8')).decode('ascii')
        self.send_osc(f'{OSC_CODE};t=action:node={node_id}:do={action};{payload}')
        return True
