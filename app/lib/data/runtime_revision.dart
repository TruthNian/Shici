import 'package:sqlite3/sqlite3.dart';

/// Transactional invalidation for long read-only preparation. Transport cursors
/// and acknowledgments do not change learning/content, and cannot starve imports.
class RuntimeRevision {
  static void ensureSchema(Database db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS runtime_state_revision(scope TEXT PRIMARY KEY,revision INTEGER NOT NULL)',
    );
    for (final scope in ['content_plan', 'restore_plan']) {
      db.execute('INSERT OR IGNORE INTO runtime_state_revision VALUES(?,0)', [
        scope,
      ]);
    }
    final tables = <String, List<String>>{
      'events': [
        'event_id',
        'device_id',
        'device_seq',
        'generation_id',
        'type',
        'occurred_at',
        'learning_day',
        'json',
      ],
      'meta': ['key', 'value'],
      'settings': ['key', 'shared', 'json'],
      'tasks': ['id', 'generation_id', 'learning_day', 'sense_id', 'json'],
      'sessions': ['id', 'generation_id', 'json', 'updated_at'],
      'content_versions': ['version', 'json', 'imported_at'],
      'restore_points': ['id', 'created_at', 'json', 'snapshot'],
    };
    final contentReplacements = <(String, String)>[];
    for (final entry in tables.entries) {
      for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
        final row = operation == 'DELETE' ? 'OLD' : 'NEW';
        final changed = operation == 'UPDATE'
            ? entry.value
                  .map((column) => 'OLD.$column IS NOT NEW.$column')
                  .join(' OR ')
            : '1';
        for (final scope in ['content_plan', 'restore_plan']) {
          String relevant(String value) {
            if (entry.key == 'events') {
              return scope == 'content_plan'
                  ? "$value.type!='restore_point'"
                  : '1';
            }
            if (entry.key == 'restore_points') {
              return scope == 'content_plan' ? '0' : '1';
            }
            if (entry.key == 'settings') {
              return "$value.key!='cloud_points'"
                  "${scope == 'content_plan' ? " AND NOT ($value.shared=0 AND $value.key IN ('theme','accent'))" : ''}";
            }
            if (entry.key == 'meta') {
              // Startup may advance this scan cursor even when no winning
              // session changed. The session rows and actual winner keys
              // independently fence both reads and pending projections.
              final winnerCursor = scope == 'content_plan'
                  ? " AND $value.key NOT GLOB 'session_winner_projection:*'"
                  : '';
              return "($value.key NOT IN ('cursor','last_synced_at','device_seq',"
                  "'workspace_revision','generation_base_revision','daily_backup_day'"
                  "${scope == 'content_plan' ? ",'remote_workspace_config'" : ''}) AND $value.key NOT LIKE 'cloud_known:%'$winnerCursor)";
            }
            return '1';
          }

          final filter = operation == 'UPDATE'
              ? '(${relevant('OLD')} OR ${relevant('NEW')})'
              : relevant(row);
          final name =
              'runtime_revision_${entry.key}_${operation.toLowerCase()}_$scope';
          final body =
              'AFTER $operation ON ${entry.key} WHEN ($changed) AND ($filter) '
              "BEGIN UPDATE runtime_state_revision SET revision=revision+1 WHERE scope='$scope'; END";
          if (scope == 'content_plan' &&
              (entry.key == 'meta' || entry.key == 'settings')) {
            // Restore-only metadata and local presentation preferences do not
            // change historical learning evidence. Keep their restore fences,
            // and upgrade existing content triggers instead of retaining the
            // old broad filters through CREATE TRIGGER IF NOT EXISTS.
            final expected = 'CREATE TRIGGER $name $body';
            final installed = db.select(
              "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?",
              [name],
            );
            if (installed.isEmpty || installed.single['sql'] != expected) {
              contentReplacements.add((name, expected));
            }
          } else {
            db.execute('CREATE TRIGGER IF NOT EXISTS $name $body');
          }
        }
      }
    }
    if (contentReplacements.isNotEmpty) {
      // Existing installations already have the old trigger names. Upgrade
      // related filters together; IF NOT EXISTS alone leaves them unchanged.
      // A savepoint is also safe when this helper runs inside an import txn.
      db.execute('SAVEPOINT shici_content_revision');
      try {
        for (final (name, sql) in contentReplacements) {
          db.execute('DROP TRIGGER IF EXISTS $name');
          db.execute(sql);
        }
        db.execute('RELEASE SAVEPOINT shici_content_revision');
      } catch (_) {
        db.execute('ROLLBACK TO SAVEPOINT shici_content_revision');
        db.execute('RELEASE SAVEPOINT shici_content_revision');
        rethrow;
      }
    }
  }

  static int read(Database db, String scope) =>
      db.select('SELECT revision FROM runtime_state_revision WHERE scope=?', [
            scope,
          ]).single['revision']
          as int;
}
