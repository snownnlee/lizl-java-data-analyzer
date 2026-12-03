package cn.lizl.project.tool.analysis.core;

import com.example.fixture.ValidatorDtos;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * {@link FieldModel#hasSensitiveField(Class)} 由 {@code ClassValue} 缓存后的契约：
 * 判定只依赖类结构，首次算出即固定，所以同一类型的多实例、多次调用必须给出同一个结论。
 */
class SensitiveFieldDetectionTest {

    @Test
    @DisplayName("同一类型的多个实例重复判定结论一致：缓存命中不改变结果")
    void shouldKeepConclusionStableForSameType() {
        ValidatorDtos.LeakyDto[] leakyInstances = {
                new ValidatorDtos.LeakyDto(), new ValidatorDtos.LeakyDto(), new ValidatorDtos.LeakyDto()};

        boolean leakyFirst = FieldModel.hasSensitiveField(ValidatorDtos.LeakyDto.class);
        boolean plainFirst = FieldModel.hasSensitiveField(ValidatorDtos.PlainDto.class);
        assertTrue(leakyFirst, "含 password 字段的类型应判为敏感");
        assertFalse(plainFirst, "无敏感字段的类型应判为非敏感");

        for (ValidatorDtos.LeakyDto instance : leakyInstances) {
            assertEquals(leakyFirst, FieldModel.hasSensitiveField(instance.getClass()),
                    "同一类型的后续判定必须与首次一致");
        }
        for (int i = 0; i < 3; i++) {
            assertEquals(plainFirst, FieldModel.hasSensitiveField(ValidatorDtos.PlainDto.class),
                    "无敏感字段的类型多次判定同样要一致");
        }
    }

    @Test
    @DisplayName("敏感字段声明在父类时子类同样判为敏感（沿父类链判定不受缓存影响）")
    void shouldDetectSensitiveFieldInSuperclass() {
        boolean first = FieldModel.hasSensitiveField(LeakyChild.class);

        assertTrue(first, "父类带 password 字段，子类应判为敏感");
        assertEquals(first, FieldModel.hasSensitiveField(LeakyChild.class), "缓存命中后结论应一致");
        assertEquals(first, FieldModel.hasSensitiveField(LeakyChild.class), "再次命中同样一致");
    }

    static class LeakyChild extends ValidatorDtos.LeakyDto {
    }
}
