import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// GitHub REST API client (PAT auth), per API_SPEC.md §2.
/// The token is only ever sent to api.github.com — never to the signed
/// redirect URLs used for logs/artifacts (§2.8).
class GitHubException implements Exception {
  GitHubException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

class GitHubUser {
  const GitHubUser({required this.login});
  final String login;
}

class GitHubRepo {
  const GitHubRepo({
    required this.fullName,
    required this.defaultBranch,
    required this.htmlUrl,
    required this.isPrivate,
  });
  final String fullName; // owner/repo
  final String defaultBranch;
  final String htmlUrl;
  final bool isPrivate;

  String get owner => fullName.split('/').first;
  String get name => fullName.split('/').last;
}

/// Result of a contents-API file write.
class PutFileResult {
  const PutFileResult({required this.path, required this.skipped, this.commitSha});
  final String path;

  /// True when the remote file already had identical bytes (no commit made).
  final bool skipped;
  final String? commitSha;
}

class WorkflowRun {
  const WorkflowRun({
    required this.id,
    required this.status,
    required this.conclusion,
    required this.htmlUrl,
    required this.headSha,
    required this.headBranch,
    required this.event,
    required this.createdAt,
  });

  final int id;

  /// queued | in_progress | completed
  final String status;

  /// success | failure | cancelled | ... (null until completed)
  final String? conclusion;
  final String htmlUrl;
  final String headSha;
  final String headBranch;
  final String event;
  final DateTime createdAt;

  bool get isCompleted => status == 'completed';
  bool get isSuccess => isCompleted && conclusion == 'success';

  factory WorkflowRun.fromJson(Map<String, dynamic> json) {
    return WorkflowRun(
      id: (json['id'] as num).toInt(),
      status: json['status'] as String? ?? '',
      conclusion: json['conclusion'] as String?,
      htmlUrl: json['html_url'] as String? ?? '',
      headSha: json['head_sha'] as String? ?? '',
      headBranch: json['head_branch'] as String? ?? '',
      event: json['event'] as String? ?? '',
      createdAt:
          DateTime.tryParse(json['created_at'] as String? ?? '') ??
              DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

class WorkflowJob {
  const WorkflowJob({
    required this.id,
    required this.name,
    required this.status,
    required this.conclusion,
  });
  final int id;
  final String name;
  final String status;
  final String? conclusion;
  bool get isFailed => status == 'completed' && conclusion == 'failure';
}

class WorkflowArtifact {
  const WorkflowArtifact({
    required this.id,
    required this.name,
    required this.sizeInBytes,
    required this.expired,
  });
  final int id;
  final String name;
  final int sizeInBytes;
  final bool expired;
}

class GitHubClient {
  GitHubClient({required this.token, http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  final String token;
  final http.Client _http;

  static const String _base = 'https://api.github.com';
  static const Duration _timeout = Duration(seconds: 60);

  Map<String, String> get _headers => {
        'Accept': 'application/vnd.github+json',
        'Authorization': 'Bearer $token',
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'LiteAgent/1.0',
      };

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.parse('$_base$path').replace(queryParameters: query);

  /// URL-encodes each path segment, keeping `/` separators literal (§2.3).
  static String _encodePath(String path) =>
      path.split('/').map(Uri.encodeComponent).join('/');

  Future<http.Response> _send(Future<http.Response> request) async {
    try {
      return await request.timeout(_timeout);
    } on TimeoutException {
      throw GitHubException('GitHub request timed out. Check your connection.');
    } on http.ClientException catch (e) {
      throw GitHubException('Network error talking to GitHub: ${e.message}');
    }
  }

  Future<http.Response> _get(String path, [Map<String, String>? query]) =>
      _send(_http.get(_uri(path, query), headers: _headers));

  Future<http.Response> _postJson(String path, Map<String, dynamic> body) =>
      _send(_http.post(
        _uri(path),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode(body),
      ));

  Future<http.Response> _putJson(String path, Map<String, dynamic> body) =>
      _send(_http.put(
        _uri(path),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode(body),
      ));

  Never _fail(http.Response res, String what) {
    var detail = '';
    try {
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      detail = decoded['message'] as String? ?? '';
      final errors = decoded['errors'];
      if (errors is List && errors.isNotEmpty) {
        detail = '$detail ${jsonEncode(errors)}';
      }
    } on FormatException {
      detail = res.body;
    }
    final suffix = detail.isEmpty ? '' : ' ($detail)';
    final String message;
    switch (res.statusCode) {
      case 401:
        message = 'GitHub token is invalid or expired. '
            'Re-enter it in Settings.$suffix';
      case 403:
        final remaining = res.headers['x-ratelimit-remaining'];
        message = remaining == '0'
            ? 'GitHub API rate limit reached. Wait and try again.$suffix'
            : 'GitHub refused ($what): the token is missing a permission. '
                'A classic PAT needs the `repo` and `workflow` scopes; '
                'workflow files cannot be written without `workflow`.$suffix';
      case 404:
        message = 'GitHub: not found while trying to $what. Check the '
            'repo name and that the token can access it.$suffix';
      case 410:
        message = 'That build artifact has expired. Run a new build.$suffix';
      case 422:
        message = 'GitHub validation failed ($what).$suffix';
      default:
        message = 'GitHub error ${res.statusCode} ($what).$suffix';
    }
    throw GitHubException(message, statusCode: res.statusCode);
  }

  // -------------------------------------------------------------------- user

  /// Validates the token, returns the account login.
  Future<GitHubUser> getUser() async {
    final res = await _get('/user');
    if (res.statusCode != 200) _fail(res, 'identify the GitHub user');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    return GitHubUser(login: decoded['login'] as String);
  }

  Future<GitHubRepo?> getRepo(String owner, String repo) async {
    final res = await _get('/repos/$owner/$repo');
    if (res.statusCode == 404) return null;
    if (res.statusCode != 200) _fail(res, 'read repo $owner/$repo');
    return _repoFromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  /// Creates a repo (private by default, auto-init so `main` exists).
  /// Throws [GitHubException] with statusCode 422 if the name is taken —
  /// callers can then reuse the existing repo via [getRepo].
  Future<GitHubRepo> createRepo(
    String name, {
    bool isPrivate = true,
    String description = 'Created by Lite Agent',
  }) async {
    final res = await _postJson('/user/repos', {
      'name': name,
      'private': isPrivate,
      'auto_init': true,
      'description': description,
    });
    if (res.statusCode != 201) _fail(res, 'create repo $name');
    return _repoFromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  GitHubRepo _repoFromJson(Map<String, dynamic> json) {
    return GitHubRepo(
      fullName: json['full_name'] as String,
      defaultBranch: json['default_branch'] as String? ?? 'main',
      htmlUrl: json['html_url'] as String? ?? '',
      isPrivate: json['private'] as bool? ?? true,
    );
  }

  // ---------------------------------------------------------------- contents

  /// Git blob SHA of [bytes] — the same SHA GitHub reports for a file, so
  /// unchanged files can be detected without downloading their content.
  static String gitBlobSha(List<int> bytes) {
    final header = utf8.encode('blob ${bytes.length}\x00');
    return sha1.convert([...header, ...bytes]).toString();
  }

  /// Remote file metadata + bytes, or null when the file does not exist.
  Future<({String sha, List<int> bytes})?> getFile(
    String owner,
    String repo,
    String path, {
    String branch = 'main',
  }) async {
    final res = await _get(
      '/repos/$owner/$repo/contents/${_encodePath(path)}',
      {'ref': branch},
    );
    if (res.statusCode == 404) return null;
    if (res.statusCode != 200) _fail(res, 'read $path');
    final decoded = jsonDecode(res.body);
    if (decoded is! Map<String, dynamic>) {
      throw GitHubException('$path is a directory, not a file.');
    }
    final sha = decoded['sha'] as String;
    final content = (decoded['content'] as String? ?? '').replaceAll(
      RegExp(r'\s'),
      '',
    );
    if (content.isNotEmpty) {
      return (sha: sha, bytes: base64Decode(content));
    }
    // Files > 1 MB come back with empty content; use the download URL.
    final downloadUrl = decoded['download_url'] as String?;
    if (downloadUrl == null) return (sha: sha, bytes: const <int>[]);
    final dl = await _send(
      _http.get(Uri.parse(downloadUrl), headers: _headers),
    );
    if (dl.statusCode != 200) _fail(dl, 'download $path');
    return (sha: sha, bytes: dl.bodyBytes);
  }

  /// Creates or updates one file (one commit). Skips the write entirely when
  /// the remote bytes are already identical. Handles the stale-sha 409 by
  /// re-reading and retrying once. Writes must be sequential (§2.4).
  Future<PutFileResult> putFile(
    String owner,
    String repo,
    String path,
    List<int> bytes, {
    required String message,
    String branch = 'main',
  }) async {
    final localSha = gitBlobSha(bytes);
    var existing = await getFile(owner, repo, path, branch: branch);
    if (existing != null && existing.sha == localSha) {
      return PutFileResult(path: path, skipped: true);
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final res = await _putJson(
        '/repos/$owner/$repo/contents/${_encodePath(path)}',
        {
          'message': message,
          'content': base64Encode(bytes),
          'branch': branch,
          if (existing != null) 'sha': existing.sha,
        },
      );
      if (res.statusCode == 200 || res.statusCode == 201) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        final commit = decoded['commit'];
        return PutFileResult(
          path: path,
          skipped: false,
          commitSha:
              commit is Map<String, dynamic> ? commit['sha'] as String? : null,
        );
      }
      if ((res.statusCode == 409 || res.statusCode == 422) && attempt == 0) {
        // Stale/missing sha: re-read and retry once with the fresh sha.
        existing = await getFile(owner, repo, path, branch: branch);
        if (existing != null && existing.sha == localSha) {
          return PutFileResult(path: path, skipped: true);
        }
        continue;
      }
      _fail(res, 'write $path');
    }
    throw GitHubException('Could not write $path after retrying.');
  }

  // ---------------------------------------------------------------- workflow

  /// Generic Android Gradle build workflow (API_SPEC.md §3.2), artifact
  /// named after the project. Falls back to a CI-installed Gradle 8.9 when
  /// the project has no wrapper, and to a debug APK when release is unsigned.
  static String buildWorkflowYaml({required String artifactName}) {
    return '''
name: Build Android APK

on:
  workflow_dispatch:
  push:
    branches: [main]

permissions:
  contents: read

concurrency:
  group: build-\${{ github.ref }}
  cancel-in-progress: true

jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    steps:
      - name: Checkout
        uses: actions/checkout@v7

      - name: Set up JDK 17
        uses: actions/setup-java@v6
        with:
          distribution: temurin
          java-version: '17'
          cache: gradle

      - name: Set up Gradle (fallback if wrapper is missing)
        uses: gradle/actions/setup-gradle@v6
        with:
          gradle-version: '8.9'

      - name: Build APK (release if signed, else debug)
        shell: bash
        run: |
          set -e
          if [ -f ./gradlew ]; then
            chmod +x ./gradlew
            GRADLE="./gradlew"
          else
            GRADLE="gradle"
          fi
          echo "Using: \$GRADLE"
          \$GRADLE assembleRelease --stacktrace || true
          APK=\$(find . -path '*/outputs/apk/release/*.apk' ! -name '*unsigned*' | head -n 1)
          if [ -z "\$APK" ]; then
            echo "No signed release APK; building debug APK instead."
            \$GRADLE assembleDebug --stacktrace
            APK=\$(find . -path '*/outputs/apk/debug/*.apk' | head -n 1)
          fi
          if [ -z "\$APK" ]; then
            echo "::error::No APK produced"
            find . -name '*.apk' || true
            exit 1
          fi
          echo "APK: \$APK"
          cp "\$APK" app.apk

      - name: Upload APK artifact
        uses: actions/upload-artifact@v7
        with:
          name: $artifactName
          path: app.apk
          if-no-files-found: error
          retention-days: 30
''';
  }

  /// Commits `.github/workflows/build.yml` if missing or changed.
  /// Needs the classic `workflow` scope (§2.5).
  Future<PutFileResult> ensureWorkflow(
    String owner,
    String repo, {
    required String artifactName,
    String branch = 'main',
  }) {
    return putFile(
      owner,
      repo,
      '.github/workflows/build.yml',
      utf8.encode(buildWorkflowYaml(artifactName: artifactName)),
      message: 'Lite Agent: build workflow',
      branch: branch,
    );
  }

  /// Triggers workflow_dispatch. GitHub returns 204 with no run id, so this
  /// returns the dispatch time; find the run with [findRunAfter].
  Future<DateTime> dispatchWorkflow(
    String owner,
    String repo, {
    String branch = 'main',
  }) async {
    final dispatchedAt = DateTime.now().toUtc();
    final res = await _postJson(
      '/repos/$owner/$repo/actions/workflows/build.yml/dispatches',
      {'ref': branch, 'inputs': <String, dynamic>{}},
    );
    if (res.statusCode != 204) _fail(res, 'trigger the build workflow');
    return dispatchedAt;
  }

  Future<List<WorkflowRun>> listRuns(
    String owner,
    String repo, {
    String branch = 'main',
    int perPage = 10,
  }) async {
    final res = await _get(
      '/repos/$owner/$repo/actions/workflows/build.yml/runs',
      {
        'per_page': '$perPage',
        'branch': branch,
        'event': 'workflow_dispatch',
      },
    );
    if (res.statusCode == 404) return [];
    if (res.statusCode != 200) _fail(res, 'list workflow runs');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final runs = decoded['workflow_runs'];
    if (runs is! List) return [];
    return runs
        .whereType<Map<String, dynamic>>()
        .map(WorkflowRun.fromJson)
        .toList();
  }

  /// Polls until the run created by a dispatch at [dispatchedAt] appears
  /// (newest workflow_dispatch run at/after dispatch time, 10s clock skew).
  Future<WorkflowRun> findRunAfter(
    String owner,
    String repo,
    DateTime dispatchedAt, {
    String branch = 'main',
    Duration timeout = const Duration(minutes: 3),
  }) async {
    final deadline = DateTime.now().add(timeout);
    final earliest = dispatchedAt.subtract(const Duration(seconds: 10));
    while (true) {
      final runs = await listRuns(owner, repo, branch: branch);
      for (final run in runs) {
        if (!run.createdAt.isBefore(earliest)) return run;
      }
      if (DateTime.now().isAfter(deadline)) {
        throw GitHubException(
          'Build was triggered but no workflow run appeared. '
          'Check the Actions tab on GitHub.',
        );
      }
      await Future<void>.delayed(const Duration(seconds: 5));
    }
  }

  Future<WorkflowRun> getRun(String owner, String repo, int runId) async {
    final res = await _get('/repos/$owner/$repo/actions/runs/$runId');
    if (res.statusCode != 200) _fail(res, 'read workflow run $runId');
    return WorkflowRun.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  /// Polls [runId] until it completes (or [timeout], default 30 min).
  /// [onStatus] fires whenever the status/conclusion changes.
  Future<WorkflowRun> waitForRun(
    String owner,
    String repo,
    int runId, {
    Duration timeout = const Duration(minutes: 30),
    Duration pollInterval = const Duration(seconds: 8),
    void Function(WorkflowRun run)? onStatus,
  }) async {
    final deadline = DateTime.now().add(timeout);
    String? lastSeen;
    while (true) {
      final run = await getRun(owner, repo, runId);
      final seen = '${run.status}/${run.conclusion}';
      if (seen != lastSeen) {
        lastSeen = seen;
        onStatus?.call(run);
      }
      if (run.isCompleted) return run;
      if (DateTime.now().isAfter(deadline)) {
        throw GitHubException(
          'Build is still ${run.status} after ${timeout.inMinutes} minutes. '
          'Watch it here: ${run.htmlUrl}',
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  Future<List<WorkflowJob>> getJobs(String owner, String repo, int runId) async {
    final res = await _get('/repos/$owner/$repo/actions/runs/$runId/jobs');
    if (res.statusCode != 200) _fail(res, 'list jobs of run $runId');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final jobs = decoded['jobs'];
    if (jobs is! List) return [];
    return jobs.whereType<Map<String, dynamic>>().map((j) {
      return WorkflowJob(
        id: (j['id'] as num).toInt(),
        name: j['name'] as String? ?? '',
        status: j['status'] as String? ?? '',
        conclusion: j['conclusion'] as String?,
      );
    }).toList();
  }

  /// Downloads a URL that 302-redirects to a signed storage URL: first
  /// request authenticated with redirects off, second request to the signed
  /// URL WITHOUT the token (§2.8).
  Future<List<int>> _downloadViaRedirect(String path, String what) async {
    final request = http.Request('GET', _uri(path))
      ..headers.addAll(_headers)
      ..followRedirects = false;
    final http.StreamedResponse streamed;
    try {
      streamed = await _http.send(request).timeout(_timeout);
    } on TimeoutException {
      throw GitHubException('GitHub request timed out ($what).');
    } on http.ClientException catch (e) {
      throw GitHubException('Network error talking to GitHub: ${e.message}');
    }
    if (streamed.statusCode == 302 || streamed.statusCode == 301) {
      final location = streamed.headers['location'];
      await streamed.stream.drain<void>();
      if (location == null) {
        throw GitHubException('GitHub redirect had no Location ($what).');
      }
      // No Authorization header on the signed URL — by design.
      final res = await _send(_http.get(Uri.parse(location)));
      if (res.statusCode != 200) {
        throw GitHubException(
          'Download failed with ${res.statusCode} ($what). Try again.',
          statusCode: res.statusCode,
        );
      }
      return res.bodyBytes;
    }
    final body = await streamed.stream.toBytes();
    _fail(
      http.Response.bytes(body, streamed.statusCode, headers: streamed.headers),
      what,
    );
  }

  /// Tail of the failed job's log, for feeding back to the model.
  /// Returns '' when the run has no failed job.
  Future<String> getFailedLogExcerpt(
    String owner,
    String repo,
    int runId, {
    int maxChars = 12000,
  }) async {
    final jobs = await getJobs(owner, repo, runId);
    final failed = jobs.where((j) => j.isFailed).toList();
    if (failed.isEmpty) return '';
    final bytes = await _downloadViaRedirect(
      '/repos/$owner/$repo/actions/jobs/${failed.first.id}/logs',
      'download build log',
    );
    final log = utf8.decode(bytes, allowMalformed: true);
    if (log.length <= maxChars) return log;
    return '...(log truncated, showing last $maxChars chars)...\n'
        '${log.substring(log.length - maxChars)}';
  }

  // --------------------------------------------------------------- artifacts

  Future<List<WorkflowArtifact>> listArtifacts(
    String owner,
    String repo,
    int runId,
  ) async {
    final res = await _get('/repos/$owner/$repo/actions/runs/$runId/artifacts');
    if (res.statusCode != 200) _fail(res, 'list artifacts of run $runId');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final artifacts = decoded['artifacts'];
    if (artifacts is! List) return [];
    return artifacts.whereType<Map<String, dynamic>>().map((a) {
      return WorkflowArtifact(
        id: (a['id'] as num).toInt(),
        name: a['name'] as String? ?? '',
        sizeInBytes: (a['size_in_bytes'] as num?)?.toInt() ?? 0,
        expired: a['expired'] as bool? ?? false,
      );
    }).toList();
  }

  /// Downloads the artifact zip (always a zip, even if named `.apk`).
  Future<List<int>> downloadArtifactZip(
    String owner,
    String repo,
    int artifactId,
  ) {
    return _downloadViaRedirect(
      '/repos/$owner/$repo/actions/artifacts/$artifactId/zip',
      'download artifact',
    );
  }

  /// Extracts the first `.apk` from an artifact [zipBytes] into [destDir]
  /// as [fileName] and returns the written file.
  static Future<File> extractApkFromZip(
    List<int> zipBytes,
    Directory destDir, {
    String fileName = 'app.apk',
  }) async {
    final archive = ZipDecoder().decodeBytes(zipBytes);
    for (final entry in archive.files) {
      if (entry.isFile && entry.name.toLowerCase().endsWith('.apk')) {
        await destDir.create(recursive: true);
        final out = File('${destDir.path}/$fileName');
        await out.writeAsBytes(entry.content);
        return out;
      }
    }
    throw GitHubException('The downloaded artifact contains no .apk file.');
  }
}
