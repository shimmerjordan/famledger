import 'package:famledger/data/models/asset_category_guess.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('名字里认得出中心词：给对应的分类', () {
    const cases = {
      'iPhone 16 Pro': 'digital',
      'MacBook Air 13': 'digital',
      'Apple Watch': 'digital',
      '二手相机': 'digital',
      '洗衣机': 'appliance',
      '西门子双开门冰箱': 'appliance',
      '面包机': 'appliance',
      '沙发': 'furniture',
      '乳胶床垫': 'furniture',
      '台灯': 'furniture',
      '跑鞋': 'clothing',
      '自行车': 'vehicle',
      '行李箱': 'luxury',
      '金戒指': 'jewelry',
      '跑步机': 'sports',
      '瑜伽垫': 'sports',
    };
    for (final MapEntry(key: name, value: category) in cases.entries) {
      expect(guessAssetCategory(name), category, reason: name);
    }
  });

  test('两个词都在：听后面那个（中文的中心词在后面）', () {
    expect(guessAssetCategory('电脑包'), 'luxury');
    expect(guessAssetCategory('电脑桌'), 'furniture');
    expect(guessAssetCategory('电视柜'), 'furniture');
    expect(guessAssetCategory('鞋柜'), 'furniture');
    expect(guessAssetCategory('衣柜'), 'furniture');
  });

  test('认不出、容易认错的：不猜', () {
    expect(guessAssetCategory(''), isNull);
    expect(guessAssetCategory('奶粉'), isNull);
    expect(guessAssetCategory('金色发卡'), isNull, reason: '「金」多半是颜色');
  });
}
