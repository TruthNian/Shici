# 拾词生活英语入门包

用 72 个词练习日常英语。先从时间安排、居家出门开始，接着学习沟通、问路、购物和健康日常。每天认识 3 个新词，约有 24 天的新词内容。先了解常用搭配，再根据拾词的每日安排完成学习和复习。

包里有 86 个常用义项、276 道练习和 164 段美式合成语音。新编义项都配有两条双语搭配、两个双语例句和中文用法。释义题、英文填空和听辨使用不同语境。听辨先听词并填写拼写，再听句子并选择该词在句中的意思。入门包收录内置的 6 个词，沿用原有词条编号，并把例句听辨接到同一套答题流程。

## 导入

在 Windows 或 Android 的拾词中打开「设置」，选择「导入内容包」，点选 `shici-open-starter-v1.zip`。ZIP 保持完整，应用会启用入门包的词库。导入后每天可以离线查词、学习和复习。

## 构建

原始释义、例句和练习在 [starter_lessons.txt](starter_lessons.txt)。构建使用 Python、Piper TTS 1.3.0 和支持 `libmp3lame` 的 FFmpeg。准备 LJ Speech 美式模型的 ONNX 和同名 `.onnx.json` 文件，保存在同一目录。生成时复用仓库内已有的六词演示素材。[Piper 声音库](https://huggingface.co/rhasspy/piper-voices/tree/main/en/en_US/ljspeech/medium)

```text
python demo/build_starter.py --model en_US-ljspeech-medium.onnx --ffmpeg ffmpeg --output dist/shici-open-starter-v1.zip
cd app
flutter test test/open_starter_package_test.dart --dart-define=SHICI_STARTER_PACKAGE=../dist/shici-open-starter-v1.zip
```

## 许可

释义、中文说明、例句和题目采用 MIT 许可证。语音使用 Piper 的 LJ Speech 美式模型合成，模型库标为 MIT，模型卡标注训练录音为公有领域。包内包含许可证和语音归属说明。[MIT 许可证](../LICENSE) · [模型卡](https://huggingface.co/rhasspy/piper-voices/blob/main/en/en_US/ljspeech/medium/MODEL_CARD)
