import 'dart:io';

import 'package:archive/archive_io.dart';

import 'package:allone/core/backup/backup_service.dart';
import 'package:allone/core/backup/recovery.dart';
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory base;
  late JsonStore source, local;
  const diary='diary/entries/one.json';
  setUp(() async {
    base=await Directory.systemTemp.createTemp('allone-import-');
    source=JsonStore(await Directory(p.join(base.path,'source')).create());
    local=JsonStore(await Directory(p.join(base.path,'local')).create());
    await local.write(diary,{'id':'one','plainText':'原件'});
  });
  tearDown(() async {
    await base.delete(recursive:true);
  });
  for (final entry in <String,Map<String,dynamic>>{
    'quest/quests/a.json': {'id':'a','todoIds':42},
    'todo/items/a.json': {'id':'a','children':[42]},
  }.entries) {
    test('异常关联或子项拒绝整包 ${entry.key}', () async {
      await local.write(entry.key, {'id':'a','title':'原件'});
      final before=await local.readText(entry.key);
      await source.write(diary, {'id':'one','plainText':'覆盖'});
      await source.write(entry.key, entry.value);
      final zip=await BackupService.exportBackup(source:source.root);
      await expectLater(BackupService.restoreFromZip(zip,destination:local.root),throwsFormatException);
      expect(await local.readText(entry.key),before);
      expect((await local.read(diary))!['plainText'],'原件');
      expect(await Recovery(local.root).points(),isEmpty);
      expect(await DataTree(local.root).stage.exists(),isFalse);
    });
  }
  test('嵌套待办和混合类型关联也需要校验', () {
    expect(()=>BackupService.validateRecord('quest/quests/a.json',
      {'id':'a','todoIds':['ok',42]}),throwsFormatException);
    expect(()=>BackupService.validateRecord('todo/items/a.json',
      {'id':'a','children':[{'id':'b','children':[{'id':'c','deadline':42}]}]}),
      throwsFormatException);
    BackupService.validateRecord('todo/items/a.json',
      {'id':'a','children':[{'id':'b'}]});
  });
  test('错形日记拒绝导入，原件不变',() async {
    final before=await local.readText(diary);
    await source.writeText(diary,'[]');
    final zip=await BackupService.exportBackup(source:source.root);
    await expectLater(BackupService.restoreFromZip(zip,destination:local.root),throwsFormatException);
    expect(await local.readText(diary),before);
    expect(await Recovery(local.root).points(),isEmpty);
    expect(await DataTree(local.root).stage.exists(),isFalse);
  });
  test('记录必须匹配路径及类型，保留兼容的列表',(){
    for(final bad in [{}, {'id':'two'}, {'id':'one','media':[1]}, {'id':'one','plainText':false},
      {'id':'one','media':[{'size':'x'}]},
      {'id':'one','timeStamp':{'enabled':1}},
      {'id':'one','locationStamp':{'lat':'x'}}]){
      expect(()=>BackupService.validateRecord(diary,Map<String,dynamic>.from(bad)),throwsFormatException);
    }
    for(final path in ['habit/logs/h.json','quest/logs/q.json']){
      BackupService.validateRecord(path,[{'id':'x'}]);
      expect(()=>BackupService.validateRecord(path,{}),throwsFormatException);
    }
    expect(()=>BackupService.validateRecord('calendar/special_days.json',{'specialDays':[{}]}),throwsFormatException);
    expect(()=>BackupService.validateRecord('ledger/transactions/a_2026-01.json',{'accountId':'b','month':'2026-01','records':[]}),throwsFormatException);
  });
  test('同名条目和缺损文件尾都在落盘前拒绝', () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string(diary, '{"id":"one"}'))
      ..addFile(ArchiveFile.string('diary/entries/two.json', '{"id":"two"}'));
    final bytes = ZipEncoder().encode(archive)!;
    final duplicate = bytes.toList();
    // 同时改写本地文件头与中央目录，构造两个同名条目。
    for (var i = 0; i <= duplicate.length - 8; i++) {
      if (String.fromCharCodes(duplicate, i, i + 8) == 'two.json') {
        duplicate.setRange(i, i + 3, 'one'.codeUnits);
      }
    }
    for (final payload in [duplicate, bytes.sublist(0, bytes.length - 1)]) {
      final zip = await File(p.join(base.path, 'case.zip')).writeAsBytes(payload);
      await expectLater(
        BackupService.restoreFromZip(zip.path, destination: local.root),
        throwsFormatException,
      );
      expect((await local.read(diary))!['plainText'], '原件');
      expect(await Recovery(local.root).points(), isEmpty);
    }
  });

  test('先留原件，再导入并可回滚，多重后缀附件保留',() async {
    const media='diary/entries/one/media/1700000000000_notes.txt.tmp';
    const photo='diary/entries/one/media/1700000000000-0.jpg';
    await source.write(diary,{'id':'one','plainText':'更新'});
    await source.writeList('habit/logs/h.json',[{'id':'h'}]);
    await source.writeText(media,'附件');
    await source.writeText(photo,'旧照片');
    final zip=await BackupService.exportBackup(source:source.root);
    await BackupService.restoreFromZip(zip,destination:local.root);
    expect((await local.read(diary))!['plainText'],'更新');
    expect(await local.readText(media),'附件');
    expect(await local.readText(photo),'旧照片');
    final recovery=Recovery(local.root);
    await recovery.restore((await recovery.points()).single);
    expect((await local.read(diary))!['plainText'],'原件');
    final recent=await BackupService.exportBackup(source:source.root,
        options:BackupOptions(mediaModifiedAfter:DateTime.utc(2025)));
    final subset=await Directory(p.join(base.path,'subset')).create();
    await BackupService.unpack(recent,subset);
    expect(await JsonStore(subset).readText(photo),isNull);
  });
  test('导入队列等待期间的编辑不会被旧包覆盖',() async {
    await source.write(diary,{'id':'one','plainText':'旧包'});
    final zip=await BackupService.exportBackup(source:source.root);
    final loading=BackupService.restoreFromZip(zip,destination:local.root);
    DataTree.revision++;
    await expectLater(loading, throwsStateError);
    expect((await local.read(diary))!['plainText'],'原件');
  });
}
