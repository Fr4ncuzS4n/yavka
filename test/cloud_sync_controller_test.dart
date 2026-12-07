// Тесты облачного контроллера: приложение правит в таблице только
// ячейки отметок, список группы подстраивается под журнал, отметки
// приложения сильнее табличных, месяц подбирается из названия таблицы.

import 'package:flutter_test/flutter_test.dart';
import 'package:yavka/data/attendance_controller.dart';
import 'package:yavka/data/cloud_settings.dart';
import 'package:yavka/data/schedule_controller.dart';
import 'package:yavka/models/attendance_entry.dart';
import 'package:yavka/models/attendance_session.dart';
import 'package:yavka/models/attendance_status.dart';
import 'package:yavka/models/schedule_lesson.dart';
import 'package:yavka/models/student.dart';
import 'package:yavka/services/cloud/cloud_sync_controller.dart';
import 'package:yavka/services/cloud/google_auth_service.dart';
import 'package:yavka/services/cloud/journal_mapping.dart';
import 'package:yavka/services/cloud/oauth/oauth_client_json.dart';
import 'package:yavka/services/cloud/oauth/oauth_models.dart';
import 'package:yavka/services/cloud/token_store.dart';

import 'support/fake_sheets_api.dart';
import 'support/month_journal_fixture.dart';

void main() {
  const group = 'БИТ-24-03';
  final date = DateTime(2026, 11, 9); // понедельник 9 ноября
  final month = DateTime(2026, 11);
  const alexey = Student(id: '1', fullName: 'Алексей Морозов');
  const maria = Student(id: '2', fullName: 'Мария Соколова');
  const tabTitle = 'НОЯБРЬ : 2026';
  const spreadsheetId = 'created-spreadsheet';

  // Блоки по рабочим дням (5 колонок цикла): пн — 3, вт — 2, ср — 1,
  // чт — 2, пт — 1. Выходных в журнале нет.
  const pairsByDay = [3, 2, 1, 2, 1];

  // Начало блока дня: колонки копятся с первой колонки после ФИО,
  // выходные (суббота и воскресенье) колонок не занимают.
  int blockStart(int day) {
    var column = 2;
    var working = 0;
    for (var d = 1; d < day; d++) {
      if (DateTime(2026, 11, d).weekday >= 6) continue;
      column += pairsByDay[working % pairsByDay.length];
      working++;
    }
    return column;
  }

  ScheduleController scheduleWith({int monday = 3}) {
    final schedule = ScheduleController.inMemory();
    for (var i = 1; i <= monday; i++) {
      schedule.add(
        ScheduleLesson(
          id: 'mon-$i',
          weekday: 1,
          startMinutes: 480 + i * 100,
          subject: 'Понедельничная пара $i',
        ),
      );
    }
    return schedule;
  }

  AttendanceController attendanceWith(Map<String, AttendanceEntry> entries) =>
      AttendanceController(
        session: AttendanceSession(
          groupName: group,
          date: date,
          students: const [alexey],
          entries: entries,
        ),
      );

  ({
    CloudSyncController cloud,
    FakeSheetsApi api,
    MemoryCloudSettingsStore settings,
    AttendanceController attendance,
    ScheduleController schedule,
  })
  build({
    Map<String, AttendanceEntry>? entries,
    bool failBatchUpdate = false,
    int monday = 3,
  }) {
    final attendance = attendanceWith(entries ?? {});
    final schedule = scheduleWith(monday: monday);
    final api = FakeSheetsApi()..failBatchUpdate = failBatchUpdate;
    final settings = MemoryCloudSettingsStore(
      const CloudSettings(
        clientId: 'test-client-id.apps.googleusercontent.com',
        clientSecret: 'test-client-secret',
      ),
    );
    final cloud = CloudSyncController(
      attendance: attendance,
      auth: GoogleAuthService(
        flow: FakeOAuthFlow(),
        tokenStore: MemoryTokenStore(),
      ),
      sheetsApi: api,
      settingsStore: settings,
      isWeb: false,
      schedule: schedule,
    );
    return (
      cloud: cloud,
      api: api,
      settings: settings,
      attendance: attendance,
      schedule: schedule,
    );
  }

  /// Подключает таблицу «НОЯБРЬ : 2026» с готовым журналом.
  Future<void> connectJournal(
    CloudSyncController cloud,
    FakeSheetsApi api, {
    Map<int, Map<String, Map<int, AttendanceEntry>>> marks = const {},
    List<Student> students = const [alexey, maria],
  }) async {
    seedJournal(
      api,
      month: month,
      pairsByDay: pairsByDay,
      students: students,
      marks: marks,
    );
    await api.createSpreadsheet('НОЯБРЬ : 2026');
    await cloud.initialize();
    await cloud.signIn();
    await cloud.connectSpreadsheet(
      'https://docs.google.com/spreadsheets/d/$spreadsheetId/edit',
    );
  }

  test('ссылка на Google Таблицу распознаётся', () {
    const id = '1AbCdEfGhIjKlMnOpQrStUvWxYz0123456789';
    expect(
      parseSpreadsheetId(
        'https://docs.google.com/spreadsheets/d/$id/edit#gid=0',
      ),
      id,
    );
    expect(parseSpreadsheetId(id), id);
    expect(parseSpreadsheetId('  $id  '), id);
    expect(parseSpreadsheetId('https://example.com/not-a-sheet'), isNull);
    expect(parseSpreadsheetId(''), isNull);
  });

  test('подключение без настройки журнала ничего не пишет в таблицу',
      () async {
    final env = build();
    await connectJournal(env.cloud, env.api);

    expect(env.cloud.error, isNull);
    expect(env.cloud.needsJournalSetup, isTrue);
    // Ни одного изменения структуры и содержимого.
    expect(env.api.batchUpdateCalls, 0);
  });

  test('настройка журнала: расспрос, проверка и сохранение', () async {
    final env = build(entries: {
      '1': AttendanceEntry(
        status: AttendanceStatus.came,
        markedAt: DateTime(2026, 11, 9, 9),
      ),
    });
    await connectJournal(env.cloud, env.api);

    // Приложение пробует раскладку и сверяет с расписанием.
    final preview = await env.cloud.previewJournal(
      tabTitle: tabTitle,
      dayRow: 1,
      fioColumn: 1,
      firstStudentRow: 3,
      pairRow: 2,
    );
    expect(preview.month, month);
    expect(preview.check.ok, isTrue);

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
        pairRow: 2,
      ),
    );

    expect(env.cloud.error, isNull);
    expect(env.cloud.needsJournalSetup, isFalse);
    // Месяц подобрался из названия таблицы.
    expect(env.cloud.journalMonth, month);

    // Сохранение настройки ничего не отправляет: отметка ждёт кнопки.
    expect(env.api.batchUpdateCalls, 0);
    await env.cloud.send();

    // Отметка «пришёл» легла во все колонки пар блока 9 ноября.
    expect(
      env.api.cell(tabTitle, 3, blockStart(9)).backgroundColor,
      0x00FF00,
    );
    expect(
      env.api.cell(tabTitle, 3, blockStart(9) + 1).backgroundColor,
      0x00FF00,
    );
    expect(
      env.api.cell(tabTitle, 3, blockStart(9) + 2).backgroundColor,
      0x00FF00,
    );
    // Писались только ячейки: никаких updateSheetProperties/mergeCells.
    for (final batch in env.api.batchRequestLog) {
      for (final request in batch) {
        expect(request, 'updateCells');
      }
    }
  });

  test('отметка ждёт кнопки «Отправить» и не уходит сама', () async {
    final env = build();
    await connectJournal(env.cloud, env.api);
    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    env.attendance.mark(
      maria,
      AttendanceStatus.came,
      DateTime(2026, 11, 9, 9, 15),
    );
    await Future<void>.delayed(Duration.zero);

    // Ни таймера, ни автосохранения: в таблицу пока ничего не ушло.
    expect(env.cloud.hasPendingChanges, isTrue);
    expect(env.api.batchUpdateCalls, 0);
    expect(env.api.cell(tabTitle, 4, blockStart(9)).backgroundColor, isNull);

    await env.cloud.send();

    expect(env.cloud.hasPendingChanges, isFalse);
    expect(env.api.batchUpdateCalls, 1);
    expect(env.api.cell(tabTitle, 4, blockStart(9)).backgroundColor, 0x00FF00);
  });

  test('отправка сначала подгоняет данные по таблице', () async {
    final env = build(
      entries: {
        '1': AttendanceEntry(
          status: AttendanceStatus.came,
          markedAt: DateTime(2026, 11, 9, 9),
        ),
      },
    );
    await connectJournal(env.cloud, env.api);
    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    // Пока приложение работало локально, в таблицу добавили студента.
    const ivan = Student(id: '4', fullName: 'Иван Новый');
    seedJournal(
      env.api,
      month: month,
      pairsByDay: pairsByDay,
      students: const [alexey, maria, ivan],
    );
    expect(
      env.attendance.students.map((student) => student.fullName),
      isNot(contains(ivan.fullName)),
    );

    await env.cloud.send();

    // Кнопка сначала сверилась с таблицей: новый студент появился в
    // списке, а локальная отметка после этого ушла в журнал.
    expect(
      env.attendance.students.map((student) => student.fullName),
      contains(ivan.fullName),
    );
    expect(
      env.api.cell(tabTitle, 3, blockStart(9)).backgroundColor,
      0x00FF00,
    );
  });

  test('настройка сохраняется между запусками', () async {
    final env = build();
    await connectJournal(env.cloud, env.api);
    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
        pairRow: 2,
        lastStudentRow: 4,
      ),
    );

    final stored = await env.settings.load();
    expect(stored.journalMapping!.tabTitle, tabTitle);
    expect(stored.journalMapping!.dayRow, 1);
    expect(stored.journalMapping!.fioColumn, 1);
    expect(stored.journalMapping!.firstStudentRow, 3);
    expect(stored.journalMapping!.pairRow, 2);
    expect(stored.journalMapping!.lastStudentRow, 4);
  });

  test('без настройки журнала синхронизация просит настроить', () async {
    final env = build();
    await connectJournal(env.cloud, env.api);

    await env.cloud.send();

    expect(env.cloud.error, contains('настройте журнал'));
  });

  test('обрывок дня пропускается — отметки за него не расставляются',
      () async {
    // Четыре пары в понедельник, а в блоке дня 3 колонки: блок —
    // обрывок, четвёртая пара в него не поместится.
    final env = build(entries: {
      '1': AttendanceEntry(
        status: AttendanceStatus.came,
        markedAt: DateTime(2026, 11, 9, 9),
      ),
    }, monday: 4);
    await connectJournal(env.cloud, env.api);

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    // Обрывок — предупреждение, а не блокировка: отправка идёт.
    expect(env.cloud.error, isNull);
    expect(env.api.batchUpdateCalls, 0);

    await env.cloud.send();
    expect(env.cloud.error, isNull);
    // Отметки за обрывок не ушли, но приложение сообщило об этом.
    expect(env.api.batchUpdateCalls, 0);
    expect(env.cloud.lastResult?.skippedDays, [9]);
    expect(env.cloud.lastResult?.skippedNote, contains('9'));
  });

  test('таблица дополняет пробелы: отметки листа приходят на пары', () async {
    final env = build();
    await connectJournal(
      env.cloud,
      env.api,
      marks: {
        9: {
          'Алексей Морозов': {
            1: AttendanceEntry(
              status: AttendanceStatus.late,
              markedAt: DateTime(2026, 11, 9, 9, 40),
            ),
          },
        },
      },
    );

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    // Отметка листа (опоздал к 9:40) пришла на пару 1 расписания;
    // студент остался с локальным идентификатором.
    expect(env.cloud.error, isNull);
    final pulled = env.attendance.entryInLesson('1', lessonKey: 'mon-1');
    expect(pulled?.status, AttendanceStatus.late);
    expect(pulled?.markedAt, DateTime(2026, 11, 9, 9, 40));
    // Список группы подтянулся по ФИО.
    expect(
      env.attendance.students.map((student) => student.fullName),
      contains(maria.fullName),
    );
  });

  test('отметки приложения не затираются таблицей', () async {
    // Локально Алексей уже отмечен на весь день, таблица по нему
    // противоречит: опоздал к 9:40 на первую пару.
    final env = build(entries: {
      '1': AttendanceEntry(
        status: AttendanceStatus.came,
        markedAt: DateTime(2026, 11, 9, 9),
      ),
    });
    await connectJournal(
      env.cloud,
      env.api,
      marks: {
        9: {
          'Алексей Морозов': {
            1: AttendanceEntry(
              status: AttendanceStatus.late,
              markedAt: DateTime(2026, 11, 9, 9, 40),
            ),
          },
        },
      },
    );

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    expect(env.cloud.error, isNull);
    // Дневная отметка приложения осталась, табличная не применилась.
    expect(env.attendance.entryFor('1')?.status, AttendanceStatus.came);
    expect(env.attendance.entryInLesson('1', lessonKey: 'mon-1'), isNull);
    // Студент остался со своим идентификатором и списком группы.
    expect(env.attendance.students.first.id, '1');
    expect(
      env.attendance.students.map((student) => student.fullName),
      contains(maria.fullName),
    );
  });

  test('студенты вне диапазона журнала удаляются из списка', () async {
    const stranger = Student(id: '3', fullName: 'Пётр Чужой');
    final attendance = AttendanceController(
      session: AttendanceSession(
        groupName: group,
        date: date,
        students: const [alexey, maria, stranger],
        entries: {
          '3': AttendanceEntry(
            status: AttendanceStatus.came,
            markedAt: DateTime(2026, 11, 9, 9),
          ),
        },
      ),
    );
    final api = FakeSheetsApi();
    final cloud = CloudSyncController(
      attendance: attendance,
      auth: GoogleAuthService(
        flow: FakeOAuthFlow(),
        tokenStore: MemoryTokenStore(),
      ),
      sheetsApi: api,
      settingsStore: MemoryCloudSettingsStore(
        const CloudSettings(
          clientId: 'test-client-id.apps.googleusercontent.com',
          clientSecret: 'test-secret',
        ),
      ),
      isWeb: false,
      schedule: scheduleWith(),
    );
    await connectJournal(cloud, api);
    await cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    // Петра в журнале нет — он уходит из списка вместе с отметкой.
    expect(cloud.error, isNull);
    expect(
      attendance.students.map((student) => student.fullName),
      ['Алексей Морозов', 'Мария Соколова'],
    );
    expect(attendance.entryFor('3'), isNull);
    // Знакомые студенты остаются со своими идентификаторами.
    expect(attendance.students.first.id, '1');
  });

  test('название без месяца — понятная ошибка вместо записи', () async {
    final env = build(entries: {
      '1': AttendanceEntry(
        status: AttendanceStatus.came,
        markedAt: DateTime(2026, 11, 9, 9),
      ),
    });
    seedJournal(
      env.api,
      month: month,
      pairsByDay: pairsByDay,
      students: const [alexey],
      tabTitle: 'Посещаемость',
    );
    await env.api.createSpreadsheet('Посещаемость');
    await env.cloud.initialize();
    await env.cloud.signIn();
    await env.cloud.connectSpreadsheet(
      'https://docs.google.com/spreadsheets/d/$spreadsheetId/edit',
    );

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: 'Посещаемость',
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    expect(env.cloud.error, contains('определить месяц'));
    expect(env.api.batchUpdateCalls, 0);
  });

  test('импорт JSON OAuth-клиента сохраняет настройки', () async {
    final env = build();
    await env.cloud.applyOAuthClientFile(
      const OAuthClientFile(
        kind: 'Desktop app',
        clientId: 'imported-id.apps.googleusercontent.com',
        clientSecret: 'imported-secret',
      ),
    );

    final stored = await env.settings.load();
    expect(stored.clientId, 'imported-id.apps.googleusercontent.com');
    expect(stored.clientSecret, 'imported-secret');
    // Клиент сразу сконфигурирован — можно входить.
    expect(env.cloud.auth.isConfigured, isTrue);

    // Web-файл дополняет настройку, а не затирает desktop-поля.
    await env.cloud.applyOAuthClientFile(
      const OAuthClientFile(
        kind: 'Web application',
        webClientId: 'web-id.apps.googleusercontent.com',
      ),
    );
    final updated = await env.settings.load();
    expect(updated.webClientId, 'web-id.apps.googleusercontent.com');
    expect(updated.clientId, 'imported-id.apps.googleusercontent.com');
    expect(updated.clientSecret, 'imported-secret');
  });

  test('ошибка прав редактора сохраняется в состоянии', () async {
    final env = build(
      entries: {
        '1': AttendanceEntry(
          status: AttendanceStatus.came,
          markedAt: DateTime(2026, 11, 9, 9),
        ),
      },
      failBatchUpdate: true,
    );
    await connectJournal(env.cloud, env.api);

    await env.cloud.saveJournalMapping(
      const JournalMapping(
        tabTitle: tabTitle,
        dayRow: 1,
        fioColumn: 1,
        firstStudentRow: 3,
      ),
    );

    await env.cloud.send();
    expect(env.cloud.error, contains('Редактор'));
    expect(env.cloud.isSignedIn, isTrue);
  });
}

class FakeOAuthFlow implements OAuthFlow {
  @override
  Future<OAuthTokens> signIn(GoogleOAuthConfig config) async {
    return OAuthTokens(
      accessToken: 'test-access-token',
      refreshToken: 'test-refresh-token',
      expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      scopes: kGoogleSheetsScopes,
    );
  }

  @override
  Future<OAuthTokens> refresh(
    GoogleOAuthConfig config,
    OAuthTokens tokens,
  ) async {
    return OAuthTokens(
      accessToken: 'refreshed-access-token',
      refreshToken: tokens.refreshToken,
      expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      scopes: tokens.scopes,
    );
  }

  @override
  Future<void> signOut(OAuthTokens? tokens) async {}
}
