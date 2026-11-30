# llm-harness-generator

> 졸업프로젝트 · C/C++ 라이브러리의 퍼징 하네스를 LLM으로 자동 생성하는 파이프라인

## 개요

C/C++ 라이브러리를 효과적으로 퍼징하기 위해서는 API의 사용 방식과 호출 관계를 고려한 하네스가 필요합니다.

이 프로젝트는 헤더 파일에서 공개 API를 추출하고, LLM을 활용해 함수의 역할과 호출 시퀀스를 설계한 뒤 퍼징 하네스를 자동 생성합니다. 컴파일에 실패한 경우 에러 로그를 기반으로 코드를 자동 수정합니다.

## 파이프라인

```text
공개 API 추출
    ↓
API 역할 분류 및 호출 시퀀스 생성
    ↓
퍼징 하네스 생성
    ↓
컴파일 검증 및 오류 수정
    ↓
AFL++ 기반 퍼징
```

## 주요 특징

- 헤더 파일 기반 공개 API 자동 추출
- API의 역할 및 함수 간 호출 관계를 고려한 시퀀스 설계
- 위험도 점수 기반 퍼징 대상 API 우선순위 선정
- 컴파일 에러 피드백 기반 하네스 자동 수정
- AFL++ 및 Sanitizer를 활용한 퍼징과 취약점 검증

## 결과

- 실험 대상: cJSON, libxml2, libyaml, libucl
- 커버리지 향상: 기존 도구 대비 cJSON의 브랜치 커버리지 25% → 46% (+21%p)
- 취약점 재현: 오픈소스 라이브러리에서 기존에 알려진 취약점 총 4건 재현 (유형)
  - Heap Buffer Overflow
  - Stack Buffer Overflow
  - Stack Overflow

## 기술 스택

Python, C/C++, OpenAI API, AFL++, AddressSanitizer, Spring Boot

## 프로젝트 구성

| 경로 | 설명 |
| --- | --- |
| `src/` | 하네스 생성 파이프라인 및 프롬프트 |
| `tools/` | 공개 API 추출 스크립트 |
| `demos/libxml2/` | libxml2 실행 예시 |
| `test/` | AFL++ 결과 집계 스크립트 |
| `fuzzweb/` | Spring Boot 기반 웹 UI |

## 실행

```bash
pip install openai
export OPENAI_API_KEY=your_api_key

cd demos/libxml2
./run.sh
```
