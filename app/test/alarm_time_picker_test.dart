import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:medbox_app/widgets/alarm_time_picker.dart';
import 'package:medbox_app/widgets/reminder_times_editor.dart';

class _PickerHost extends StatefulWidget {
  const _PickerHost();

  @override
  State<_PickerHost> createState() => _PickerHostState();
}

class _PickerHostState extends State<_PickerHost> {
  TimeOfDay? result;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ElevatedButton(
              key: const Key('open_time_picker'),
              onPressed: () async {
                final TimeOfDay? picked = await showAlarmTimePicker(
                  context,
                  initialTime: const TimeOfDay(hour: 8, minute: 30),
                );
                if (mounted) setState(() => result = picked);
              },
              child: const Text('打开'),
            ),
            if (result != null)
              Text(
                'RESULT ${result!.hour.toString().padLeft(2, '0')}:${result!.minute.toString().padLeft(2, '0')}',
              ),
          ],
        ),
      ),
    );
  }
}

class _TimesHost extends StatefulWidget {
  const _TimesHost();

  @override
  State<_TimesHost> createState() => _TimesHostState();
}

class _TimesHostState extends State<_TimesHost> {
  List<String> times = <String>[];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          ReminderTimesEditor(
            times: times,
            addButtonKey: const Key('add_time_button'),
            onChanged: (List<String> next) {
              setState(() => times = next);
            },
          ),
          const SizedBox(height: 12),
          Text('TIMES:${times.join(',')}'),
        ],
      ),
    );
  }
}

void main() {
  testWidgets('添加提醒时间：上下滑动双滚轮（不是时钟表盘），可滑动改小时', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: _PickerHost()));
    await tester.tap(find.byKey(const Key('open_time_picker')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('time_wheel_hour')), findsOneWidget);
    expect(find.byKey(const Key('time_wheel_minute')), findsOneWidget);
    expect(find.byType(ListWheelScrollView), findsNWidgets(2));
    expect(find.byType(TimePickerDialog), findsNothing);
    // 初始 08:30，小时向上滑一格 → 09
    await tester.drag(find.byKey(const Key('time_wheel_hour')), const Offset(0, -48));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('time_picker_confirm')));
    await tester.pumpAndSettle();
    expect(find.text('RESULT 09:30'), findsOneWidget);
  });

  testWidgets('添加提醒时间：保留键盘输入模式（24 小时制 07:35）', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: _PickerHost()));
    await tester.tap(find.byKey(const Key('open_time_picker')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('time_picker_mode_toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('time_picker_hour_input')), findsOneWidget);
    expect(find.byKey(const Key('time_picker_minute_input')), findsOneWidget);
    expect(find.byKey(const Key('time_wheel_hour')), findsNothing);

    await tester.enterText(find.byKey(const Key('time_picker_hour_input')), '07');
    await tester.enterText(find.byKey(const Key('time_picker_minute_input')), '35');
    await tester.tap(find.byKey(const Key('time_picker_confirm')));
    await tester.pumpAndSettle();
    expect(find.text('RESULT 07:35'), findsOneWidget);
  });

  testWidgets('键盘输入非法时间显示错误，不上报', (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: _PickerHost()));
    await tester.tap(find.byKey(const Key('open_time_picker')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('time_picker_mode_toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('time_picker_hour_input')), '24');
    await tester.enterText(find.byKey(const Key('time_picker_minute_input')), '99');
    await tester.tap(find.byKey(const Key('time_picker_confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('time_picker_error')), findsOneWidget);
    expect(find.byType(TimePickerDialog), findsNothing);
    expect(find.textContaining('RESULT'), findsNothing);
  });

  testWidgets('ReminderTimesEditor 接入滚轮选择器：选 07:35 后加入提醒行', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: _TimesHost()));
    await tester.tap(find.byKey(const Key('add_time_button')));
    await tester.pumpAndSettle();
    // 不再是旧的时钟表盘
    expect(find.byType(TimePickerDialog), findsNothing);
    expect(find.byKey(const Key('time_wheel_hour')), findsOneWidget);

    // 用保留的键盘输入方式选时间
    await tester.tap(find.byKey(const Key('time_picker_mode_toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('time_picker_hour_input')), '07');
    await tester.enterText(find.byKey(const Key('time_picker_minute_input')), '35');
    await tester.tap(find.byKey(const Key('time_picker_confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey<String>('reminder_time_row_07:35')), findsOneWidget);
    expect(find.text('TIMES:07:35'), findsOneWidget);
  });
}
