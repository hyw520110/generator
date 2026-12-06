package org.hyw.tools.generator.web;

import org.junit.Test;
import org.slf4j.LoggerFactory;

import static org.junit.Assert.assertEquals;

public class LoggingConfigurationTest {
    @Test
    public void managedLoggingBackendIsAvailable() {
        assertEquals("ch.qos.logback.classic.LoggerContext",
                LoggerFactory.getILoggerFactory().getClass().getName());
    }
}
