package ${packagePath};

import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.util.StringUtils;

<#assign servletPkg = (global.javaVersion == '8' || global.javaVersion == '11') ? 'javax' : 'jakarta'>
import ${servletPkg}.servlet.*;
import ${servletPkg}.servlet.annotation.WebFilter;
import ${servletPkg}.servlet.http.HttpServletRequest;
import java.io.IOException;

/**
 * XSS过滤处理
 */
@Component
@Order(1)
@WebFilter(filterName = "xssFilter", urlPatterns = "/*")
public class XssFilter implements Filter {

    @Override
    public void init(FilterConfig filterConfig) throws ServletException {
        // Init xss config if any
    }

    @Override
    public void doFilter(ServletRequest request, ServletResponse response, FilterChain chain) throws IOException, ServletException {
        HttpServletRequest req = (HttpServletRequest) request;
        String path = req.getServletPath();
        
        // 排除某些无需XSS过滤的路径
        if (StringUtils.hasText(path) && path.startsWith("/api/upload")) {
            chain.doFilter(request, response);
            return;
        }
        
        XssHttpServletRequestWrapper xssRequest = new XssHttpServletRequestWrapper((HttpServletRequest) request);
        chain.doFilter(xssRequest, response);
    }

    @Override
    public void destroy() {
    }
}
