#!/usr/bin/env python
# License: GPLv3 Copyright: 2026, Kovid Goyal <kovid at kovidgoyal.net>

import json
import re
from base64 import standard_b64decode, standard_b64encode

from kitty.constants import read_kitty_resource
from kitty.fast_data_types import ESC_CSI, ESC_OSC
from kitty.semantic_tree import (
    BAD_TREE_RETRY,
    BAD_TREE_TRIES,
    DEMAND,
    DEMAND_RETRY,
    IDLE,
    MAX_DEPTH,
    MAX_SEQUENCE_BYTES,
    MODE_NUMERIC_ACTIONS,
    MODE_SESSION,
    MODE_TEXT_ACTIONS,
    RESYNC,
    Incomplete,
    InvalidUpdate,
    SemanticTree,
    apply_update,
    capabilities,
    decode_payload,
    new_key,
)

from .base import BaseTest, Callbacks, parse_bytes

KEY = '12345.54321.33333'
CAPABILITIES = capabilities(KEY)


def node(node_id, role='text', **kw):
    return {'id': node_id, 'role': role, **kw}


def full(*nodes, **kw):
    return {'full': True, 'seq': 1, 'root': 1, 'focus': 1, 'name': 't', 'nodes': list(nodes), **kw}


TREE = full(
    node(1, 'group', label='Search', children=[2, 3]),
    node(2, 'searchbox', value='ab', actions=['set_value', 'nonsense']),
    node(3, 'option', label='one', actions=['click'], custom_actions=[{'id': 7, 'label': 'Stage'}]),
    focus=3,
)


def body(payload, params=None):
    if params is None:
        params = 't=update:f=1' if payload.get('full') else 't=update'
    if isinstance(payload, bytes):
        data = payload
    else:
        # lone surrogates can only be sent escaped
        data = json.dumps(payload, ensure_ascii='\ud800' in json.dumps(payload, ensure_ascii=False)).encode()
    return f'{params}:k={KEY};'.encode() + standard_b64encode(data).rstrip(b'=')


def chunked(payload, group, size=40):
    head, _, data = body(payload).partition(b';')
    chunks = [data[i : i + size] for i in range(0, len(data), size)]
    for i, c in enumerate(chunks):
        m = ':m=1' if i < len(chunks) - 1 else ''
        yield head + f':i={group}:n={i}{m};'.encode() + c


def load_examples(name):
    # Copied from tests/ in https://github.com/osc508/spec, which describes the format
    return json.loads(read_kitty_resource(f'semantic_tree_{name}.json', __name__.rpartition('.')[0]))


class TestSemanticTree(BaseTest):
    def session(self, wanted=True, modes=(MODE_NUMERIC_ACTIONS,)):
        self.sent, self.osc, self.logged = [], [], []
        s = SemanticTree(self.sent.append, self.osc.append, self.logged.append)
        s.new_key = lambda: KEY
        s.set_wanted(wanted, 0)
        s.set_mode(MODE_SESSION, True, 0)
        for m in modes:
            s.set_mode(m, True, 0)
        return s

    def take(self):
        ans = self.sent[:]
        del self.sent[:]
        return ans

    def test_semantic_tree_lifecycle(self):
        s = self.session(wanted=False)
        self.ae(self.take(), [CAPABILITIES])
        self.ae(CAPABILITIES, '?508;1;1;4;1024;10000;7;12345;54321;33333y')
        s.set_wanted(True, 0)
        s.set_wanted(True, 0)
        self.ae(self.take(), [DEMAND])
        # a demand that is not answered is repeated with backoff
        for now, expected in ((1.9, 0), (2, 1), (5.9, 0), (6, 1), (13.9, 0), (14, 1)):
            self.assertFalse(s.poll(now))
            self.ae(len(self.take()), expected, now)
        # the first chunk of a full update postpones the retry
        s.handle_escape_code(next(chunked(TREE, 1)), 29)
        s.poll(30)
        self.ae(self.take(), [])
        s.poll(29 + DEMAND_RETRY)
        self.ae(self.take(), [DEMAND])
        self.assertTrue(s.handle_escape_code(body(TREE), 31.5))
        s.poll(1000)
        self.ae(self.take(), [])
        s.set_wanted(False, 0)
        self.ae(self.take(), [IDLE])
        # action modes do not outlive the session
        s.set_mode(MODE_TEXT_ACTIONS, True, 0)
        s.set_mode(MODE_SESSION, True, 0)
        self.assertIsNone(s.tree)
        self.assertFalse(s.mode_is_set(MODE_NUMERIC_ACTIONS) or s.mode_is_set(MODE_TEXT_ACTIONS))
        self.take()
        s.set_mode(MODE_SESSION, False, 0)
        s.set_mode(MODE_NUMERIC_ACTIONS, True, 0)
        self.assertFalse(s.mode_is_set(MODE_NUMERIC_ACTIONS))
        self.assertFalse(s.handle_escape_code(body(TREE), 0))
        self.ae(self.take(), [])

        # the program going away
        s.set_mode(MODE_SESSION, True, 0, foreground_process_group=10)
        self.assertFalse(s.poll(1, 10))
        self.assertTrue(s.poll(1, 11))
        self.assertFalse(s.enabled)
        s.set_mode(MODE_SESSION, True, 0)
        self.assertFalse(s.on_alternate_screen_exit())
        s.set_mode(MODE_SESSION, True, 0, on_alternate_screen=True)
        self.assertTrue(s.on_alternate_screen_exit())

    def test_semantic_tree_updates(self):
        s = self.session()
        self.take()

        def send(payload, ok=True, now=0.0, params=None):
            self.ae(s.handle_escape_code(body(payload, params), now), ok, payload)

        send(TREE)
        self.ae((s.tree.focus, set(s.tree.nodes), s.tree.nodes[2]['actions']), (3, {1, 2, 3}, ['set_value']))
        # nodes are replaced whole, and those no longer reachable are dropped
        send({'seq': 2, 'nodes': [node(1, 'group', children=[2, 4]), node(4)]})
        self.ae((s.tree.focus, set(s.tree.nodes)), (1, {1, 2, 4}))
        self.assertNotIn('label', s.tree.nodes[1])
        # removing a node that is still a child is an error, which leaves the tree as it was
        send({'seq': 3, 'removed': [2]}, ok=False)
        self.ae((self.take(), set(s.tree.nodes)), ([RESYNC], {1, 2, 4}))
        # only one demand is outstanding
        send({'seq': 3, 'nodes': [node(4)]}, ok=False)
        self.ae(self.take(), [])
        send(TREE)
        send({'seq': 3}, ok=False)
        self.ae(self.take(), [RESYNC])
        send({'seq': 9}, params='t=update:f=1', ok=False)
        send(TREE, params='t=update', ok=False)
        send(TREE)

        # region
        self.assertIsNone(s.tree.region)
        send({'seq': 2, 'region': {'rows': 5}})
        send({'seq': 3})
        self.ae(s.tree.region, {'rows': 5, 'cursor': 4})
        send({'seq': 4, 'region': {'rows': 5, 'cursor': 0}})
        self.ae(s.tree.region, {'rows': 5, 'cursor': 0})
        send({'seq': 5, 'region': None})
        self.assertIsNone(s.tree.region)
        self.ae(json.loads(s.as_json())['region'], {})
        s.handle_escape_code(f't=clear:k={KEY}'.encode(), 0)
        self.assertIsNone(s.tree)
        self.ae(s.as_json(), b'')
        self.ae(self.take(), [])

        # A bad full update is never answered immediately
        bad = full(node(1, children=[2]))
        for i in range(BAD_TREE_TRIES + 1):
            send(bad, ok=False, now=100 * i)
            s.poll(100 * i + BAD_TREE_RETRY - 0.1)
            self.ae(self.take(), [])
            s.poll(100 * i + BAD_TREE_RETRY)
            self.ae(self.take(), [RESYNC] if i < BAD_TREE_TRIES else [])

    def test_semantic_tree_tables(self):
        def tables(*nodes):
            s = self.session()
            self.assertTrue(s.handle_escape_code(body(full(*nodes)), 0))
            ans = json.loads(s.as_json())
            return ans['tables'], {x['id']: (x['table'], *x['place']) for x in ans['nodes'] if 'place' in x}

        # cells are where the program says or else where they are in the tree
        for given in (True, False):

            def cell(node_id, role, row, col):
                return node(node_id, role, **({'row': row, 'col': col} if given else {}))

            t, places = tables(
                node(1, 'grid', children=[10, 20, 30]),
                node(10, 'row', children=[11, 12]),
                cell(11, 'columnheader', 0, 0),
                cell(12, 'columnheader', 0, 1),
                node(20, 'row', children=[21, 22]),
                cell(21, 'rowheader', 1, 0),
                cell(22, 'gridcell', 1, 1),
                node(30, 'row', children=[31, 32]),
                cell(31, 'rowheader', 2, 0),
                cell(32, 'gridcell', 2, 1),
            )
            self.ae(places, {11: (1, 0, 0), 12: (1, 0, 1), 21: (1, 1, 0), 22: (1, 1, 1), 31: (1, 2, 0), 32: (1, 2, 1)})
            self.ae(t, {'1': {'cells': [11, 12, 21, 22, 31, 32], 'column_headers': {'0': [11], '1': [12]}, 'row_headers': {'1': [21], '2': [31]}}})

        # a long table that has scrolled, two rows of headers in a group, and a table in a cell
        nodes = (
            node(2, 'rowgroup', children=[10, 20]),
            node(10, 'row', children=[11, 12]),
            node(11, 'columnheader'),
            node(12, 'columnheader'),
            node(20, 'row', children=[22]),
            node(22, 'columnheader', col=1),
            node(30, 'row', children=[31, 32], row=900),
            node(31, 'cell'),
            node(32, 'cell', children=[40]),
            node(40, 'table', children=[41]),
            node(41, 'row', children=[42]),
            node(42, 'cell'),
        )
        t, places = tables(node(1, 'table', rows=50001, children=[2, 30]), *nodes)
        self.ae(t['1']['column_headers'], {'0': [11], '1': [12, 22]})
        self.ae((places[31], places[32], places[42]), ((1, 900, 0), (1, 900, 1), (40, 0, 0)))
        self.ae(t['40'], {'cells': [42], 'column_headers': {}, 'row_headers': {}})
        # the header row was not sent
        t, places = tables(node(1, 'table', rows=50001, children=[30]), *nodes)
        self.ae((t['1']['column_headers'], places[32]), ({}, (1, 900, 1)))

        # the nodes themselves stay as they were sent
        s = self.session()
        s.handle_escape_code(body(full(node(1, 'grid', children=[2]), node(2, 'row', children=[3]), node(3, 'gridcell'))), 0)
        s.as_json()
        self.assertNotIn('place', s.tree.nodes[3])
        self.ae(tables(node(1, 'group')), ({}, {}))

    def test_semantic_tree_validation(self):
        def check(update, reason=''):
            s = self.session()
            ok = s.handle_escape_code(body(update), 0)
            self.ae(ok, not reason, self.logged)
            if reason:
                self.assertIn(reason, self.logged[-1])
            return s.tree

        check(full(node(1, children=[1])), 'more than one parent')
        check(full(node(1, children=[2, 2]), node(2)), 'more than one parent')
        check(full(node(1), node(1)), 'twice')
        check(full(node(0)), 'id')
        check(full(node(True)), 'id')
        check(full(node(1, label='a\x1bb')), 'control')
        check(full(node(1, label='a\nb')), 'control')
        check(full(node(1, value='a\nb')), 'control')
        check(full(node(1, 'log', value='a\n\tb')))
        check(full(node(1, 'textbox', multiline=True, value='a\nb')))
        check(full(node(1, label='é' * 512)))
        check(full(node(1, label='é' * 513)), 'too long')
        check(full(node(1, label='\ud800')), 'JSON')
        check(full(node(1, num=float('nan'))), 'JSON')
        check(full(node(1, label=None, checked=None)))
        check(full(node(1), name=None), 'without name')
        deep = [node(i, children=[i + 1]) for i in range(1, MAX_DEPTH)]
        check(full(*deep, node(MAX_DEPTH)))
        check(full(*deep, node(MAX_DEPTH, children=[MAX_DEPTH + 1]), node(MAX_DEPTH + 1)), 'deep')
        # bidi controls are replaced so that offsets remain valid
        self.ae(check(full(node(1, value='a\u202eb\u2066'))).nodes[1]['value'], 'a\u200bb\u200b')
        # passwords
        t = check(full(node(1, 'textbox', protected=True, value='secret', sel={'anchor': 0, 'focus': 1})))
        self.assertFalse({'value', 'sel'} & set(t.nodes[1]))
        # three fields have new names since draft 0.3.22, the old ones still work
        new = {'active_descendant': 7, 'selection': {'anchor': 1, 'focus': 2}}
        for fields in (new, {'active': 7, 'sel': new['selection']}, {**new, 'active': 8, 'sel': {'anchor': 0, 'focus': 0}}):
            n = check(full(node(1, 'combobox', value='ab', **fields))).nodes[1]
            self.ae((n['active'], n['sel']), (7, new['selection']))
        for fields in ({'secret': True}, {'secret': 'no'}, {'secret': 0}, {'secret': True, 'protected': False}, {'secret': False, 'protected': True}):
            n = check(full(node(1, 'textbox', value='hunter2', **fields))).nodes[1]
            self.assertTrue(n['protected'])
            self.assertNotIn('value', n)
        # what an element opens
        for popup in ('menu', 'listbox', 'tree', 'grid', 'dialog'):
            self.ae(check(full(node(1, 'button', has_popup=popup))).nodes[1]['has_popup'], popup)
        for popup in (True, False, None, 'true', 'tooltip', ['menu'], {'menu': 1}):
            self.assertNotIn('has_popup', check(full(node(1, 'button', has_popup=popup))).nodes[1])
        # which way an element goes
        for role in ('slider', 'tablist', 'toolbar', 'menubar', 'separator', 'scrollbar', 'listbox', 'menu', 'tree', 'radiogroup'):
            for orientation in ('horizontal', 'vertical'):
                self.ae(check(full(node(1, role, orientation=orientation))).nodes[1]['orientation'], orientation)
        for orientation in (True, None, 'undefined', 'Vertical', ['vertical'], {'vertical': 1}):
            self.assertNotIn('orientation', check(full(node(1, 'slider', orientation=orientation))).nodes[1])
        for role in ('button', 'group', 'list', 'tab', 'progressbar'):
            self.assertNotIn('orientation', check(full(node(1, role, orientation='vertical'))).nodes[1])
        # only some elements can be partly checked
        for role in ('radio', 'menuitemradio', 'switch'):
            self.assertIs(check(full(node(1, role, checked='mixed'))).nodes[1]['checked'], False)
            self.assertIs(check(full(node(1, role, checked=True))).nodes[1]['checked'], True)
        for role in ('checkbox', 'menuitemcheckbox', 'option', 'treeitem'):
            self.ae(check(full(node(1, role, checked='mixed'))).nodes[1]['checked'], 'mixed')
        # what is in trees must not be logged
        secret = 'hunter2'
        for u in (full(node(1, label=secret + '\x00')), full(node(1, children=secret)), full(node(secret)), full(secret)):
            check(u, ' ')
            self.assertNotIn(secret, ''.join(self.logged))

    def test_semantic_tree_chunking(self):
        s = self.session()
        chunks = list(chunked(TREE, 1))
        self.assertGreater(len(chunks), 3)
        # the limit is on the time between chunks, not on the total
        for i, c in enumerate(chunks):
            self.ae(s.handle_escape_code(c, i * 0.9), i == len(chunks) - 1)

        def discarded(*seq):
            s = self.session()
            self.take()
            for now, c in seq:
                self.assertFalse(s.handle_escape_code(c, now))
            # An incomplete full update leaves the demand unanswered
            self.assertTrue(s.waiting)
            self.ae(s.bad_trees, 0)
            return s

        # the last chunk alone would do as a whole message
        discarded((0, body(TREE, 't=update:f=1:i=1:n=2')))
        # there is no telling which chunk one without an index is
        discarded((0, chunks[0].replace(b':n=0', b'')), *((0, c) for c in chunks[1:]))
        discarded(*((0, re.sub(rb':n=\d+', b'', c)) for c in chunks[:-1]))
        s = discarded(*((0, c) for i, c in enumerate(chunks) if i != 1))
        discarded(*((0, c) for c in chunks[1:]))
        discarded((0, chunks[0]), *((1.1, c) for c in chunks[1:]))
        # interrupted by another message, the tail must not be mistaken for a message
        s = discarded((0, chunks[0]), (0, next(chunked(TREE, 2))), *((0, c) for c in chunks[1:]))
        for i, c in enumerate(chunked(TREE, 3)):
            s.handle_escape_code(c, 0)
        self.assertIsNotNone(s.tree)
        discarded((0, f't=update:f=1:k={KEY};!!!!'.encode()))
        discarded((0, body(b'{nope', 't=update:f=1')))
        discarded((0, f't=update:f=1:k={KEY};'.encode() + b'A' * MAX_SEQUENCE_BYTES))

    def test_semantic_tree_keys(self):
        a, b = new_key(), new_key()
        self.assertNotEqual(a, b)
        for part in a.split('.'):
            self.assertTrue(1 <= int(part) <= 65535 and str(int(part)) == part, a)

        s = self.session()
        self.take()
        wrong = '', ':k=', ':k=1.1.1', f':k={KEY}.1', f':k=0{KEY}', f':k={KEY[:-1]}'
        for k in wrong:
            self.assertFalse(s.handle_escape_code(body(TREE).replace(f':k={KEY}'.encode(), k.encode()), 0), k)
            self.assertIsNone(s.tree)
        # they do not interrupt a chunked message, postpone a retry or ask for a new tree
        first, *rest = chunked(TREE, 1)
        s.handle_escape_code(first, 0)
        s.handle_escape_code(b't=clear', 0)
        s.handle_escape_code(b't=update:f=1:i=1:n=1;AAAA', 0)
        for c in rest:
            s.handle_escape_code(c, 0)
        self.assertIsNotNone(s.tree)
        s.handle_escape_code(body({'seq': 9}, 't=update').replace(f':k={KEY}'.encode(), b''), 0)
        s.handle_escape_code(b't=clear', 0)
        self.assertIsNotNone(s.tree)
        self.ae(self.take(), [])
        self.ae(self.logged, [])
        # every session has its own, also if the mode was already set
        s.new_key = lambda: '1.2.3'
        s.set_mode(MODE_SESSION, True, 0)
        self.ae(self.take()[0], '?508;1;1;4;1024;10000;7;1;2;3y')
        self.assertFalse(s.handle_escape_code(body(TREE), 0))
        self.assertTrue(s.handle_escape_code(body(TREE).replace(KEY.encode(), b'1.2.3'), 0))

    def test_semantic_tree_actions_and_announcements(self):
        s = self.session()
        s.handle_escape_code(body(full(node(1, children=[70000]), node(70000, actions=['click', 'set_value'], custom_actions=[{'id': 7, 'label': 'x'}]))), 0)
        self.take()
        self.assertTrue(s.act(70000, 'click'))
        self.assertTrue(s.act(70000, 'custom', {'id': 7}))
        self.ae(self.take(), ['?508;4;1;4464;1y', '?508;4;1;4464;12;7y'])
        for args in ((70000, 'expand'), (1, 'click'), (5, 'click'), (70000, 'custom', {'id': 8}), (70000, 'set_value', {'value': 'x'})):
            self.assertFalse(s.act(*args), args)
        s.set_mode(MODE_TEXT_ACTIONS, True, 0)
        self.assertTrue(s.act(70000, 'set_value', {'value': 'é'}))
        prefix, _, payload = self.osc[0].rpartition(';')
        self.ae(prefix, '508;t=action:node=70000:do=set_value')
        self.ae(json.loads(standard_b64decode(payload + '=' * (-len(payload) % 4))), {'value': 'é'})
        self.ae(self.take(), [])

        # control characters are removed, except new lines and tabs where the value can have them
        s.handle_escape_code(
            body(
                full(
                    node(1, children=[2, 3, 4]),
                    *(node(i, r, actions=['set_value'], **kw) for i, r, kw in ((2, 'textbox', {}), (3, 'textbox', {'multiline': True}), (4, 'code', {}))),
                )
            ),
            0,
        )
        for node_id, expected in ((2, 'abc[201~'), (3, 'a\tb\nc[201~'), (4, 'a\tb\nc[201~')):
            self.assertTrue(s.act(node_id, 'set_value', {'value': 'a\tb\nc\r\x1b[201~\x9b\x7f\0'}))
            payload = self.osc[-1].rpartition(';')[2]
            self.ae(json.loads(standard_b64decode(payload + '=' * (-len(payload) % 4))), {'value': expected}, node_id)
        self.take()

        def announce(text, now=0.0, **kw):
            return s.handle_escape_code(body({'text': text, **kw}, 't=announce'), now)

        for i in range(6):
            self.ae(announce(str(i), i / 10), i < 4)
        self.ae([a.text for a in s.take_announcements()], ['0', '1', '2', '3'])
        # the latest is said once the second is over
        self.assertFalse(announce('x', 0.6))
        self.ae(s.late_announcement_due_at, 1)
        self.assertFalse(s.release_late_announcement(0.9))
        self.assertTrue(s.release_late_announcement(1))
        self.assertIsNone(s.late_announcement_due_at)
        self.assertFalse(s.release_late_announcement(3))
        self.ae([a.text for a in s.take_announcements()], ['x'])
        # and before anything newer
        for i in range(5):
            announce(str(i), 3)
        self.assertTrue(announce('y', 4, priority='assertive'))
        self.ae([tuple(a) for a in s.take_announcements()], [(x, False) for x in '01234'] + [('y', True)])
        for i in range(5):
            announce(str(i), 6)
        s.end()
        self.assertIsNone(s.late_announcement_due_at)
        s.set_mode(MODE_SESSION, True, 0)
        self.assertFalse(announce('a\x07', 5))

    def test_semantic_tree_in_screen(self):
        # the path from the bytes a program writes to the session
        test = self

        class C(Callbacks):
            def __init__(self):
                super().__init__()
                self.tree = SemanticTree(
                    lambda x: self.screen.send_escape_code_to_child(ESC_CSI, x), lambda x: self.screen.send_escape_code_to_child(ESC_OSC, x)
                )
                self.tree.new_key = lambda: KEY
                self.tree.set_wanted(True, 0)
                self.supported = False

            def semantic_tree_set_mode(self, mode, on):
                self.tree.set_mode(mode, on, 0, not self.screen.is_main_linebuf())

            def semantic_tree_mode_is_set(self, mode):
                return self.tree.mode_is_set(mode) if self.supported else None

            def semantic_tree_message(self, data, hold):
                self.tree.handle_escape_code(data, 0, hold)

            def semantic_tree_release(self):
                self.tree.release()

            def on_alternate_screen_exit(self):
                self.tree.on_alternate_screen_exit()

        c = C()
        c.screen = s = c.new_screen(5, 20)

        def send(data, reply=b''):
            c.wtcbuf = b''
            parse_bytes(s, data)
            test.ae(c.wtcbuf, reply)

        osc = b'\x1b]508;' + body(TREE) + b'\x1b\\'
        enabled = f'\x1b[{CAPABILITIES}\x1b[{DEMAND}'.encode()
        send(b'\x1b[?2508$p', b'\x1b[?2508;0$y')
        c.supported = True
        send(osc)
        self.assertIsNone(c.tree.tree)
        send(b'\x1b[?2508$p\x1b[?2510$p', b'\x1b[?2508;2$y\x1b[?2510;2$y')
        send(b'\x1b[?2508h\x1b[?2509h\x1b[?2508$p\x1b[?2509$p', enabled + b'\x1b[?2508;1$y\x1b[?2509;1$y')
        send(osc.replace(b'\x1b\\', b'\x07'))
        self.assertIsNotNone(c.tree.tree)
        # nothing is printed
        self.ae(str(s.line(0)), '')
        # updates are in step with synchronized output
        send(f'\x1b[?2026h\x1b]508;t=clear:k={KEY}\x1b\\'.encode())
        self.assertIsNotNone(c.tree.tree)
        send(b'\x1b[?2026l')
        self.assertIsNone(c.tree.tree)
        # leaving the alternate screen only ends sessions that started on it
        send(b'\x1b[?1049h\x1b[?1049l')
        self.assertTrue(c.tree.enabled)
        send(b'\x1b[?1049h\x1b[?2508h', enabled)
        send(b'\x1b[?1049l')
        self.assertFalse(c.tree.enabled)

    def test_semantic_tree_shared_updates(self):
        def apply(old, update):
            return apply_update(old, decode_payload(standard_b64encode(update.encode())))

        def check(expected, actual):
            if expected is None:
                self.assertIn(actual, (None, False, []))
            else:
                self.ae((type(expected) is bool, expected), (type(actual) is bool, actual))

        for case in load_examples('updates'):
            with self.subTest(case['name']):
                before = tree = None
                for update in case.get('before', ()):
                    before = apply(before, update)
                try:
                    tree, result = apply(before, case['update']), 'applied'
                except Incomplete:
                    result = 'incomplete'
                except InvalidUpdate:
                    result = 'rejected'
                self.ae(case['result'], result)
                for key, expected in case.get('expect', {}).items():
                    if key != 'nodes':
                        check(expected, getattr(tree, key))
                        continue
                    for node_id, fields in expected.items():
                        actual = tree.nodes.get(int(node_id))
                        self.ae(fields is None, actual is None)
                        for field, value in (fields or {}).items():
                            check(value, actual.get(field))

    def test_semantic_tree_shared_messages(self):
        class C(Callbacks):
            now = 0

            def semantic_tree_message(self, data, hold):
                tree.handle_escape_code(data, self.now, hold)

        for case in load_examples('messages'):
            with self.subTest(case['name']):
                tree = self.session()
                c = C()
                s = c.new_screen(5, 20)
                for write in case['writes']:
                    c.now += write['after'] / 1000
                    parse_bytes(s, write['bytes'].encode())
                announced = [{'text': a.text, 'priority': 'assertive' if a.assertive else 'polite'} for a in tree.take_announcements()]
                self.ae(case['expect'], {'seq': tree.tree.seq if tree.tree else None, 'announced': announced})
