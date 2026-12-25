#!/usr/bin/env python3
# 生成导入测试夹具：python3 make_fixtures.py（需要 openpyxl、pyzipper 和系统的 zip 命令）。
# Node 只能解码 GBK 不能编码，所以支付宝样例得在这里产出二进制；版式照真实导出抄，
# 前面的说明文字、末尾的汇总行、订单号后面的制表符都是真账单里有的东西。

import datetime
import os
import subprocess
import tempfile

import openpyxl
import pyzipper

HERE = os.path.dirname(os.path.abspath(__file__))

ALIPAY_HEAD = [
    '------------------------------------------------------------------------------------',
    '导出信息：',
    '姓名：张三',
    '支付宝账户：zha***@example.com',
    '起始时间：[2026-09-01 00:00:00]    终止时间：[2026-09-15 23:59:59]',
    '导出交易类型：[全部]',
    '导出时间：[2026-09-16 09:12:30]',
    '共8笔记录',
    '收入：2笔 287.00元',
    '支出：5笔 191.50元',
    '不计收支：1笔 500.00元',
    '',
    '特别提示：',
    '1.本回单内容可表明支付宝受理了此笔业务，但不代表对应交易的实际结果，请勿将本回单作为交易成功的凭证。',
    '2.支付宝为用户提供交易明细查询服务，交易明细的时间以支付宝系统记录为准。',
    '------------------------支付宝（中国）网络技术有限公司  电子客户回单------------------------',
    '交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注,',
]

ALIPAY_ROWS = [
    '2026-09-15 12:30:05,餐饮美食,美团,mei***@meituan.com,美团订单-26091511100300001,支出,35.00,花呗,交易成功,2026091522001100001\t,T200P26091500001\t,,',
    '2026-09-14 08:15:00,交通出行,滴滴出行,did***@didiglobal.com,"滴滴快车,早高峰",支出,23.50,招商银行储蓄卡(8888),交易成功,2026091422001100002\t,,,',
    '2026-09-13 19:02:11,日用百货,永辉超市,/,超市购物,支出,105.00,余额宝,交易成功,2026091322001100003\t,,"周末采购\n顺便买了水果",',
    '2026-09-12 10:00:00,投资理财,余额宝,/,余额宝-转入,不计收支,500.00,招商银行储蓄卡(8888),交易成功,2026091222001100004\t,,,',
    '2026-09-11 21:40:00,餐饮美食,喜茶,xic***@heytea.com,喜茶订单,支出,28.00,花呗,交易关闭,2026091122001100005\t,,,',
    '2026-09-10 14:20:00,退款,优衣库,uni***@uniqlo.cn,退款-T恤,收入,199.00,花呗,退款成功,2026091022001100006\t,,,',
    '2026-09-09 09:00:00,转账红包,李四,138****0000,转账收款,收入,88.00,余额,交易成功,2026090922001100007\t,,朋友还钱,',
    '2026-09-08 11:11:11,其他,测试商户,/,零元单,支出,0.00,花呗,交易成功,2026090822001100008\t,,,',
]

ALIPAY_TAIL = [
    '------------------------------------------------------------------------------------',
    '共8笔记录',
    '已收入:2笔,287.00元',
    '已支出:5笔,191.50元',
    '导出时间:[2026-09-16 09:12:30]    用户:zha***@example.com',
]

WECHAT_HEAD = [
    ['微信支付账单明细'],
    ['微信昵称：[小明]'],
    ['起始时间：[2026-09-01 00:00:00] 终止时间：[2026-09-15 23:59:59]'],
    ['导出类型：[全部]'],
    ['导出时间：[2026-09-16 09:20:11]'],
    [],
    ['共7笔记录'],
    ['收入：1笔 200.00元'],
    ['支出：5笔 206.00元'],
    ['中性交易：1笔 1000.00元'],
    ['注：'],
    ['1. 充值/提现/理财通购买/零钱通存取/信用卡还款等交易，将计入中性交易'],
    ['2. 本明细仅展示当前账单中的交易，不包括已删除的记录'],
    ['3. 本明细仅供个人对账使用'],
    [],
    ['----------------------微信支付账单明细列表--------------------'],
    ['交易时间', '交易类型', '交易对方', '商品', '收/支', '金额(元)', '支付方式', '当前状态', '交易单号', '商户单号', '备注'],
]

WECHAT_ROWS = [
    ['2026-09-15 07:45:12', '商户消费', '早餐铺', '包子豆浆', '支出', '¥12.00', '零钱', '支付成功', '4200002026091500001\t', '100001\t', '/'],
    ['2026-09-14 18:30:00', '扫二维码付款', '楼下水果店', '收款方备注:二维码收款', '支出', '¥45.00', '招商银行(8888)', '已转账', '1000050001202609140001\t', '/', '/'],
    ['2026-09-13 12:00:00', '微信红包', '小红', '/', '收入', '¥200.00', '/', '已存入零钱', '1000039901202609130001\t', '/', '/'],
    ['2026-09-12 09:00:00', '零钱充值', '招商银行(8888)', '/', '/', '¥1000.00', '招商银行(8888)', '充值完成', '1000050001202609120001\t', '/', '/'],
    ['2026-09-11 20:10:00', '商户消费', '美团外卖', '美团订单', '支出', '¥68.00', '零钱', '已全额退款', '4200002026091100005\t', '100005\t', '/'],
    ['2026-09-10 16:00:00', '商户消费', '瑞幸咖啡', '生椰拿铁', '支出', '¥51.00', '零钱', '已退款(¥20.00)', '4200002026091000006\t', '100006\t', '/'],
    ['2026-09-09 10:00:00', '转账', '小刚', '/', '支出', '¥30.00', '零钱', '已退还', '1000050001202609090007\t', '/', '/'],
]


def csv_line(cells):
    def q(c):
        return '"' + c.replace('"', '""') + '"' if any(ch in c for ch in ',"\n') else c
    return ','.join(q(c) for c in cells)


ZIP_PASSWORD = '246810'


def encrypted_zips():
    """支付宝、微信发到邮箱的是带密码的 zip。两种加密各做一个，都用别家的工具，免得自己加密自己解密看不出错。"""
    # 微信：传统的 ZipCrypto，表格在一层目录里。
    with tempfile.TemporaryDirectory() as tmp:
        folder = '微信支付账单(20260901-20260915)'
        os.mkdir(os.path.join(tmp, folder))
        with open(os.path.join(HERE, 'wechat.xlsx'), 'rb') as f:
            data = f.read()
        with open(os.path.join(tmp, folder, folder + '.xlsx'), 'wb') as f:
            f.write(data)
        out = os.path.join(HERE, 'wechat_zipcrypto.zip')
        if os.path.exists(out):
            os.remove(out)
        subprocess.run(['zip', '-q', '-r', '-P', ZIP_PASSWORD, out, folder], cwd=tmp, check=True)

    # 支付宝：WinZip AES-256。
    with pyzipper.AESZipFile(os.path.join(HERE, 'alipay_aes.zip'), 'w', compression=pyzipper.ZIP_DEFLATED,
                             encryption=pyzipper.WZ_AES) as z:
        z.setpassword(ZIP_PASSWORD.encode())
        z.write(os.path.join(HERE, 'alipay_gbk.csv'), '支付宝交易明细(20260901-20260915).csv')


def main():
    with open(os.path.join(HERE, 'alipay_gbk.csv'), 'wb') as f:
        f.write('\r\n'.join(ALIPAY_HEAD + ALIPAY_ROWS + ALIPAY_TAIL + ['']).encode('gbk'))

    width = len(WECHAT_HEAD[-1])
    lines = [csv_line(r + [''] * (width - len(r))) if len(r) < width else csv_line(r) for r in WECHAT_HEAD]
    lines += [csv_line(r) for r in WECHAT_ROWS]
    with open(os.path.join(HERE, 'wechat.csv'), 'wb') as f:
        f.write(b'\xef\xbb\xbf' + '\n'.join(lines + ['']).encode('utf-8'))

    # 表格版的交易时间存成真正的日期单元格（Excel 序列号），检验按列语义换算。
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = '微信支付账单明细'
    for r in WECHAT_HEAD:
        ws.append(r)
    for r in WECHAT_ROWS:
        when = datetime.datetime.strptime(r[0], '%Y-%m-%d %H:%M:%S')
        ws.append([when] + [c.rstrip('\t') for c in r[1:]])
        ws.cell(row=ws.max_row, column=1).number_format = 'yyyy-mm-dd hh:mm:ss'
    wb.save(os.path.join(HERE, 'wechat.xlsx'))

    encrypted_zips()


if __name__ == '__main__':
    main()
