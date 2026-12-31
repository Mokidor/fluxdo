import 'dart:convert';

import 'package:common_ui/common_ui.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flux_ui/flux_ui.dart';
import 'package:fluxdo/l10n/s.dart';
import 'package:fluxdo/models/category.dart';
import 'package:fluxdo/models/topic.dart';
import 'package:fluxdo/pages/edit_topic_page.dart';
import 'package:fluxdo/providers/discourse_providers.dart';
import 'package:fluxdo/providers/draft_store_provider.dart';
import 'package:fluxdo/providers/theme_provider.dart';
import 'package:fluxdo/services/discourse/discourse_service.dart';
import 'package:fluxdo/services/local_notification_service.dart'
    show navigatorKey;
import 'package:fluxdo/services/preloaded_data_service.dart';
import 'package:fluxdo/utils/platform_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/memory_draft_store.dart';

const _raw = '这是符合最小长度要求的话题首楼原始正文内容。';
const _title = '这是符合最小长度要求的话题标题';

final _firstPostReadOnlyJson = <String, dynamic>{
  'id': 21,
  'username': 'author',
  'avatar_template': '',
  'cooked': '<p>正文</p>',
  'raw': _raw,
  'post_number': 1,
  'post_type': 1,
  'created_at': '2026-01-01T00:00:00Z',
  'updated_at': '2026-01-01T00:00:00Z',
  'can_edit': false,
};

void main() {
  testWidgets(
    '仅具备话题元数据编辑权限（富文本默认开启）时切换等级权限子分类可正常保存并清理不兼容标签',
    (tester) async {
      PlatformUtils.debugDesktopOverride = false;
      addTearDown(() => PlatformUtils.debugDesktopOverride = null);
      SharedPreferences.setMockInitialValues({'pref_use_rich_composer': true});
      FlutterSecureStorage.setMockInitialValues({
        'linux_do_username': 'tester',
      });
      final prefs = await SharedPreferences.getInstance();

      final requests = <RequestOptions>[];
      final dio = DiscourseService().dio;
      final mock = InterceptorsWrapper(
        onRequest: (request, handler) {
          requests.add(request);
          if (request.method == 'GET' && request.path == '/posts/21.json') {
            handler.resolve(
              Response(requestOptions: request, data: _firstPostReadOnlyJson),
            );
            return;
          }
          handler.resolve(
            Response(
              requestOptions: request,
              data: {
                'basic_topic': {'id': 11, 'title': _title},
              },
            ),
          );
        },
      );
      dio.interceptors.insert(0, mock);
      addTearDown(() => dio.interceptors.remove(mock));

      await tester.runAsync(() async {
        await PreloadedDataService().hydrateFromHtml(
          '<meta id="data-discourse-setup"><script id="data-preloaded" type="application/json">${jsonEncode({
            'currentUser': {'id': 1, 'username': 'tester'},
            'siteSettings': {
              'min_topic_title_length': 6,
              'min_first_post_length': 10,
              'max_post_length': 10000,
            },
            'site': {'categories': [], 'top_tags': []},
          })}</script>',
        );
      });

      final baseCategory = Category.fromJson({
        'id': 100,
        'name': '福利羊毛',
        'slug': 'welfare',
        'color': '4b73e6',
        'permission': 1,
        'allow_global_tags': true,
      });
      final lv2Category = Category.fromJson({
        'id': 202,
        'name': '福利羊毛, Lv2',
        'slug': 'welfare-lv2',
        'parent_category_id': 100,
        'read_restricted': true,
        'color': '4b73e6',
        'permission': 1,
        'allow_global_tags': false,
        'allowed_tags': <String>[],
        'allowed_tag_groups': <String>[],
      });

      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          localDraftStoreProvider.overrideWithValue(MemoryDraftStore()),
          categoriesProvider.overrideWith(
            (_) async => [baseCategory, lv2Category],
          ),
          tagsProvider.overrideWith((_) async => ['抽奖']),
          canTagTopicsProvider.overrideWith((_) async => true),
        ],
      );
      addTearDown(container.dispose);

      EditTopicResult? editResult;
      final page = EditTopicPage(
        topicDetail: TopicDetail(
          id: 11,
          title: _title,
          slug: 'test',
          postsCount: 1,
          postStream: PostStream(posts: [], stream: [21]),
          categoryId: 100,
          tags: const [Tag(id: 88, name: '抽奖')],
          closed: false,
          archived: false,
          canEdit: true,
        ),
        firstPost: Post.fromJson(_firstPostReadOnlyJson),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: TranslationProvider(
            child: AppWindow(
              navigatorKey: navigatorKey,
              locale: const Locale('zh'),
              supportedLocales: AppLocaleUtils.supportedLocales,
              home: FluxScaffold(
                body: Builder(
                  builder: (context) => FluxButton(
                    variant: FluxButtonVariant.plain,
                    onPressed: () async {
                      editResult = await Navigator.of(context)
                          .push<EditTopicResult>(
                            InteractionPageRoute<EditTopicResult>(
                              builder: (_) => page,
                            ),
                          );
                    },
                    child: const Text('打开编辑话题'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开编辑话题'));
      await tester.pumpAndSettle();

      // 点击当前分类触发器，切换到受限等级分类「福利羊毛, Lv2」
      await tester.tap(find.text('福利羊毛'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('福利羊毛, Lv2'));
      await tester.pumpAndSettle();

      requests.clear();
      await tester.tap(find.byKey(const ValueKey('composer-header-submit')));
      await tester.pumpAndSettle();

      final putRequests = requests
          .where((r) => r.method == 'PUT' && r.path == '/t/-/11.json')
          .toList();
      expect(putRequests, hasLength(1));
      expect(
        putRequests.single.contentType,
        contains(Headers.jsonContentType),
      );
      expect(putRequests.single.data, {
        'category_id': 202,
        'tags': <Map<String, dynamic>>[],
      });

      expect(editResult, isNotNull);
      expect(editResult!.categoryId, 202);
      expect(editResult!.tags, isEmpty);
      expect(find.byType(EditTopicPage), findsNothing);
    },
  );

  test('updateTopic 保留已有标签 ID 与新增标签名称并在错误时透传 DioException', () async {
    final requests = <RequestOptions>[];
    var shouldFail = false;
    final dio = DiscourseService().dio;
    final mock = InterceptorsWrapper(
      onRequest: (request, handler) {
        requests.add(request);
        if (shouldFail) {
          handler.reject(
            DioException(
              requestOptions: request,
              type: DioExceptionType.badResponse,
              response: Response(
                requestOptions: request,
                statusCode: 403,
                data: {
                  'errors': ['没有权限将该话题移动到此分类'],
                },
              ),
            ),
          );
          return;
        }
        handler.resolve(
          Response(
            requestOptions: request,
            data: {
              'basic_topic': {'id': 99, 'title': _title},
            },
          ),
        );
      },
    );
    dio.interceptors.insert(0, mock);
    addTearDown(() => dio.interceptors.remove(mock));

    await DiscourseService().updateTopic(
      topicId: 99,
      categoryId: 203,
      tags: const ['已存在标签', '新标签'],
      existingTags: const [Tag(id: 77, name: '已存在标签')],
    );

    expect(requests, hasLength(1));
    expect(requests.single.contentType, contains(Headers.jsonContentType));
    expect(requests.single.data, {
      'category_id': 203,
      'tags': [
        {'id': 77, 'name': '已存在标签'},
        {'name': '新标签'},
      ],
    });

    shouldFail = true;
    await expectLater(
      DiscourseService().updateTopic(topicId: 99, categoryId: 204),
      throwsA(isA<DioException>()),
    );
  });
}
