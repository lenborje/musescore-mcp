import tempfile
from pathlib import Path
import unittest
import zipfile

from musescore_mcp.name_choir_parts import rename_archive, rename_parts_xml


def part(pid, voice):
    return f'<Part id="{pid}"><trackName>Old</trackName><Instrument id="{voice}"><longName>Old</longName><shortName>O.</shortName><trackName>Old</trackName></Instrument></Part>'


def score():
    return '<museScore><Score>' + part('1','soprano') + part('2','soprano') + part('3','alto') + part('4','pipe-organ') + '<Staff id="1"><Measure><Chord><Note><pitch>66</pitch><tpc>20</tpc></Note></Chord></Measure></Staff></Score></museScore>'


class ChoirNamingTests(unittest.TestCase):
    def test_number_duplicates_but_not_singletons_and_leave_unselected_parts(self):
        xml = score()
        updated, changes = rename_parts_xml(xml, ['3','2','1'])
        self.assertEqual([c['longName'] for c in changes], ['Sopran 1','Sopran 2','Alt'])
        self.assertEqual([c['shortName'] for c in changes], ['S. 1','S. 2','A.'])
        self.assertIn(part('4','pipe-organ'), updated)
        self.assertEqual(updated.split('<Staff id="1">')[1], xml.split('<Staff id="1">')[1])
        self.assertEqual(rename_parts_xml(updated,['1','2','3'])[0], updated)
        only_one, _ = rename_parts_xml(xml,['2'])
        self.assertIn('<longName>Sopran</longName>',only_one)
        self.assertIn(part('1','soprano'),only_one)

    def test_every_satb_class_uses_the_same_rule(self):
        xml='<museScore><Score>'+''.join(part(str(i),v) for i,v in enumerate(['soprano','alto','alto','tenor','tenor','bass','bass']))+'</Score></museScore>'
        _, changes=rename_parts_xml(xml,[str(i) for i in range(7)])
        self.assertEqual([c['longName'] for c in changes],['Sopran','Alt 1','Alt 2','Tenor 1','Tenor 2','Bas 1','Bas 2'])

    def test_reject_unknown_or_nonvocal_parts(self):
        for ids in [[],['99'],['4']]:
            with self.subTest(ids=ids), self.assertRaises(ValueError):
                rename_parts_xml(score(),ids)

    def test_archive_preserves_other_entries_and_writes_exact_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/'choir.mscz'
            with zipfile.ZipFile(path,'w') as z:
                z.comment=b'archive comment'
                z.writestr('score.mscx',score())
                z.writestr('audiosettings.json',b'{"sounds":"unchanged"}')
            before=path.read_bytes()
            _, backup=rename_archive(path,['1','2','3'],dry_run=True)
            self.assertIsNone(backup)
            self.assertEqual(path.read_bytes(),before)
            _, backup=rename_archive(path,['1','2','3'])
            self.assertEqual(backup.read_bytes(),before)
            with zipfile.ZipFile(path) as z:
                self.assertEqual(z.comment,b'archive comment')
                self.assertEqual(z.read('audiosettings.json'),b'{"sounds":"unchanged"}')
                self.assertIn(b'Sopran 1',z.read('score.mscx'))
            unchanged=path.read_bytes()
            with self.assertRaises(ValueError):
                rename_archive(path,['99'])
            self.assertEqual(path.read_bytes(),unchanged)
            _, backup2=rename_archive(path,['1','2','3'])
            self.assertIsNone(backup2)


if __name__=='__main__':
    unittest.main()
