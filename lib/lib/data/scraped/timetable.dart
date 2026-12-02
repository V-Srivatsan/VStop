import 'package:universal_html/parsing.dart' show parseHtmlDocument;
import 'package:intl/intl.dart';
import 'package:vstop/lib/webview.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../remote/firestore.dart';

import 'package:objectbox/objectbox.dart';
import 'package:vstop/objectbox.g.dart';
import 'package:vstop/lib/db.dart';

@Entity()
class TimetableEntry {
  int id;
  var course = ToOne<Course>();
  var semester = ToOne<Semester>();
  @Unique() String classId;
  List<String> slots; String? venue;

  List<String> present, absent;
  String? grade;

  @Backlink('entry')
  final marks = ToMany<Mark>();

  TimetableEntry({
    this.id = 0, required this.classId, required this.venue, this.grade,
    this.slots = const [], this.present = const [], this.absent = const []
  });

  double get percentage {
    final total = present.length + absent.length;
    if (total == 0) return .nan;
    return present.length / total;
  }
  int get od_used => present.where((e) => e.endsWith('.')).length;
  bool get isLab => slots.any((s) => s.contains('L'));

  Future<DocumentSnapshot> getCloudData() async => await Firestore('marks').getDoc(classId);
  Future<void> setCloudData(DocumentSnapshot snapshot, Map<String, dynamic> data) async =>
      await Firestore('marks').setDoc(snapshot, data);
}


class Timetable {
  static final _box = Database.getBox<TimetableEntry>();
  final Semester sem;
  Timetable(String code) : sem = SemStore.getSem(code)!;

  static void clear() => _box.removeAll();

  Future<void> fetch() async {
    final res = await WebView.request(
        "https://vtopcc.vit.ac.in/vtop/processViewTimeTable",
        {"semesterSubId": sem.code}
    );

    final doc = parseHtmlDocument(res);
    final rows = doc.querySelectorAll("table:not(#timeTableStyle) tr:not(:first-child):not(:last-child)");

    List<TimetableEntry> entries = [];
    final courseBox = Database.getBox<Course>();
    Map<String, Course> courseCache = {};

    for (var row in rows) {
      final children = row.children;
      if (children.length != 12) continue;

      Course? course = CourseStore.getCourse(children[2].text!.trim().split(" - ").first.trim());
      if (course == null) {
        final info = children[2].text!.trim().split(" - ");
        final code = info.first.trim(), name = info.last.split("(").first.trim();
        final double credits = .parse(children[3].innerText.split(" ").last.trim());

        if (courseCache[code] != null) courseCache[code]!.credits += credits;
        else {
          String type = info.last.split("(").last.trim();
          type = (
              info[0] == 'P' ? 'PJT' :
              info[0] == 'E' ? 'ETL' :
              info[0] == 'O' ? 'OC' :
              info[0] == 'L' ? 'LO' : 'TH'
          );

          courseCache[code] = Course(code: code, name: name, type: type, credits: credits);
          courseBox.put(courseCache[code]!);
          course = courseCache[code]!;
        }
      }
      final loc = children[7].text!.trim().split("-");
      final slots = loc.length == 3 ? loc.first.trim().split("+") : null;
      final venue = loc.length == 3 ? '${loc[1].trim()}-${loc[2].trim()}' : null;

      final entry = TimetableEntry(
        classId: children[6].text!.trim(),
        slots: slots ?? [], venue: venue
      );
      entry.semester.target = sem; entry.course.target = course;
      entries.add(entry);
    }

    _box.putMany(entries);
  }
  Future<void> fetchAttendance() async {
    final entries = Map<String, TimetableEntry>.fromEntries(
      getCourses().map((entry) => MapEntry(entry.classId, entry))
    );

    // This request "fixes" the session issue
    // The session has to request a semester timetable before requested detailed view
    await WebView.request(
        "https://vtopcc.vit.ac.in/vtop/processViewStudentAttendance",
        { "semesterSubId": sem.code }
    );

    List<Future<void>> requests = [];

    for (String classId in entries.keys) {
      if (entries[classId]!.slots.isEmpty) continue;

      entries[classId]!.present = []; entries[classId]!.absent = [];

      requests.add(() async {
        final res = await WebView.request(
            "https://vtopcc.vit.ac.in/vtop/processViewAttendanceDetail",
            // { "classId": classId, "slotName": entries[classId]!.slots.join("+") }
            {
              "semesterSubId": sem.code,
              "courseId": "CH_${entries[classId]!.course.target!.code}_00100",
              "courseType":
                  entries[classId]!.course.target!.type == "ETL" ?
                  (entries[classId]!.isLab ? "ELA" : "ETH") : entries[classId]!.course.target!.type
            }
        );
        final doc = parseHtmlDocument(res);
        final rows = doc.querySelectorAll('table#StudentAttendanceDetailDataTable tbody tr');
        for (var row in rows) {
          if (row.children.length == 1) continue;
          final date = DateFormat("yyyyMMdd")
              .format(DateFormat("dd-MM-yyyy").parse(row.children[1].text!.trim()));

          final od = row.children[4].text!.trim()[0] == "O";
          final present = row.children[4].text!.trim()[0] == "P";

          final slots = row.children[2].text!.trim().split("+").length;
          if (present || od)
            for (int i=0; i < slots; i++) entries[classId]!.present.add('$date${od ? '.' : ""}');
          else
            for (int i=0; i < slots; i++) entries[classId]!.absent.add(date);
        }
      }().catchError((err){}));
    }

    await Future.wait(requests);
    _box.putMany(entries.values.toList());
  }

  List<TimetableEntry> getCourses() {
    final query = _box.query(TimetableEntry_.semester.equals(sem.id)).build();
    final res = query.find();
    query.close();
    return res;
  }

  Map<Course, List<TimetableEntry>> getCourseMap() {
    final entries = getCourses();
    final courseMap = <Course, List<TimetableEntry>>{};
    for (var entry in entries) {
      final course = entry.course.target!;
      courseMap.putIfAbsent(course, () => []).add(entry);
    }
    return courseMap;
  }
}